#if !os(watchOS)
import CloudKit
import Foundation
import SwiftData
import Testing

@testable import AnchorCore

@Suite("Remote device command execution")
@MainActor
struct AnchorDeviceCommandTests {
    private let device = UUID()
    private let generation = UUID()

    private func command(_ action: AnchorDeviceCommand.Action, _ body: [String: Any] = [:],
                         expectedSessionID: UUID? = nil, consent: UUID? = nil,
                         issuedAt: Date = .now, expiresIn: TimeInterval = 120) throws -> AnchorDeviceCommand {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        return AnchorDeviceCommand(id: UUID(), targetDeviceID: device, consentGeneration: consent ?? generation,
                                   action: action, issuedAt: issuedAt, expiresAt: issuedAt.addingTimeInterval(expiresIn),
                                   expectedSessionID: expectedSessionID,
                                   args: try AnchorDeviceCommand.Arguments.decode(json, action: action))
    }

    private func timestamp(_ value: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: value)
    }

    @Test("Rejects unknown fields, note content, invalid durations and missing versions")
    func argumentBoundary() throws {
        #expect(throws: (any Error).self) {
            try command(.start, ["intent": "Test", "minutes": 25, "notes": "Private"])
        }
        #expect(throws: (any Error).self) {
            try command(.end, ["reason": "completed"], expectedSessionID: UUID())
        }
        #expect(throws: (any Error).self) {
            try command(.end, ["reason": "abandoned"], expectedSessionID: UUID())
        }
        #expect(throws: (any Error).self) {
            try command(.extend, ["minutes": 0], expectedSessionID: UUID())
        }
        #expect(throws: (any Error).self) {
            try command(.deleteBlock, ["blockID": UUID().uuidString])
        }
        #expect(throws: (any Error).self) {
            try command(.capture, ["text": "Private"], expectedSessionID: UUID())
        }
        #expect(throws: (any Error).self) {
            try command(.createTemplate, ["templateID": UUID().uuidString, "title": "T", "plannedSeconds": 600,
                                          "kind": "routine", "flexibility": "fixed", "weekdayMask": 128,
                                          "startMinutesFromMidnight": 540, "day": timestamp(.now), "timeZone": "UTC"])
        }
    }

    @Test("Timer commands require the exact current session and preserve native capture behavior")
    func timerLifecycle() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        let executor = AnchorDeviceCommandExecutor(controller: controller, context: context)
        func apply(_ command: AnchorDeviceCommand) -> AnchorDeviceReceipt {
            executor.execute(command, deviceID: device, generation: generation)
        }
        let stale = try command(.start, ["intent": "Test", "minutes": 25], consent: UUID())
        #expect(apply(stale).errorCode == .consent)
        let expired = try command(.start, ["intent": "Test", "minutes": 25], issuedAt: .now.addingTimeInterval(-200))
        #expect(apply(expired).errorCode == .expired)
        let valid = try command(.start, ["intent": "Test", "minutes": 25])
        let started = apply(valid)
        #expect(started.status == .applied)
        let sessionID = try #require(started.sessionID)
        #expect(apply(valid).errorCode == .sessionState)
        #expect(apply(try command(.pause, expectedSessionID: UUID())).errorCode == .sessionState)
        #expect(apply(try command(.pause, expectedSessionID: sessionID)).sessionState == "paused")
        #expect(apply(try command(.extend, ["minutes": 5], expectedSessionID: sessionID)).errorCode == .sessionState)
        let resumed = apply(try command(.resume, expectedSessionID: sessionID))
        #expect(resumed.status == .applied)
        #expect(resumed.capturePresented)
        let draftID = UUID()
        let secondDraftID = UUID()
        controller.reportCaptureDraft(draftID, hasContent: true)
        controller.reportCaptureDraft(secondDraftID, hasContent: true)
        #expect(apply(try command(.dismissCapture, expectedSessionID: sessionID)).errorCode == .protected)
        #expect(apply(try command(.end, expectedSessionID: sessionID)).errorCode == .protected)
        #expect(controller.isCapturing)
        controller.reportCaptureDraft(draftID, hasContent: false)
        #expect(apply(try command(.dismissCapture, expectedSessionID: sessionID)).errorCode == .protected)
        controller.reportCaptureDraft(secondDraftID, hasContent: false)
        #expect(apply(try command(.dismissCapture, expectedSessionID: sessionID)).status == .applied)
        #expect(!controller.isCapturing)
        #expect(apply(try command(.extend, ["minutes": 5], expectedSessionID: sessionID)).status == .applied)
        #expect(controller.session?.plannedSeconds == 1800)
        let finished = apply(try command(.end, ["reason": "endedEarly"], expectedSessionID: sessionID))
        #expect(finished.status == .applied)
        #expect(finished.sessionID == sessionID)
        #expect(finished.sessionState == "finished")
        #expect(controller.session == nil)
        #expect(try context.fetchCount(FetchDescriptor<FocusSession>()) == 1)
    }

    @Test("Planner metadata edits reject stale versions and preserve the local private details")
    func plannerWrites() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        let executor = AnchorDeviceCommandExecutor(controller: controller, context: context)
        func apply(_ command: AnchorDeviceCommand) -> AnchorDeviceReceipt {
            executor.execute(command, deviceID: device, generation: generation)
        }
        let id = UUID()
        var args: [String: Any] = ["blockID": id.uuidString, "title": "Test block",
                                    "plannedStart": timestamp(.now.addingTimeInterval(3600)),
                                    "plannedSeconds": 1200, "kind": "focus", "flexibility": "flexible"]
        let created = apply(try command(.createBlock, args))
        #expect(created.status == .applied)
        #expect(created.result?.affectedRecordIDs == [id])
        #expect(apply(try command(.createBlock, args)).errorCode == .stale)
        let block = try #require(context.fetch(FetchDescriptor<PlanBlock>()).first)
        block.details = "Private local notes"
        try context.save()
        args["title"] = "Updated"
        args["expectedUpdatedAt"] = timestamp(block.updatedAt.addingTimeInterval(-30))
        #expect(apply(try command(.updateBlock, args)).errorCode == .stale)
        #expect(block.title == "Test block")
        args["expectedUpdatedAt"] = timestamp(block.updatedAt)
        #expect(apply(try command(.updateBlock, args)).status == .applied)
        #expect(block.title == "Updated")
        #expect(block.details == "Private local notes")
        let delete = try command(.deleteBlock, ["blockID": id.uuidString, "expectedUpdatedAt": timestamp(block.updatedAt)])
        block.externalEventKey = "local test linkage"
        try context.save()
        #expect(apply(delete).errorCode == .protected)
        block.externalEventKey = nil
        try context.save()
        #expect(apply(delete).status == .applied)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Linked edits validate the current block before touching the export; failed deletion remains retryable")
    func linkedPlannerWrites() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let block = PlanBlock(title: "Linked", plannedStart: start, plannedSeconds: 300)
        block.reminderExternalIdentifier = "local-owned-reminder"
        block.reminderLastSyncedAt = .now
        context.insert(block)
        try context.save()
        var mutations: [LinkedReminderMutation] = []
        var refuseDeletion = true
        let executor = AnchorDeviceCommandExecutor(controller: controller, context: context) { snapshot, mutation in
            #expect(snapshot.id == block.id)
            #expect(snapshot.reminderExternalIdentifier == "local-owned-reminder")
            mutations.append(mutation)
            if mutation == .delete && refuseDeletion { throw RemindersSyncError.unsafeLink }
        }
        func apply(_ command: AnchorDeviceCommand) -> AnchorDeviceReceipt {
            executor.execute(command, deviceID: device, generation: generation)
        }
        var args: [String: Any] = ["blockID": block.id.uuidString, "title": "Renamed",
                                  "plannedStart": timestamp(start), "plannedSeconds": 300,
                                  "kind": "focus", "flexibility": "flexible",
                                  "expectedUpdatedAt": timestamp(block.updatedAt.addingTimeInterval(-5))]
        #expect(apply(try command(.updateBlock, args)).errorCode == .stale)
        #expect(mutations.isEmpty)
        args["expectedUpdatedAt"] = timestamp(block.updatedAt)
        #expect(apply(try command(.updateBlock, args, consent: UUID())).errorCode == .consent)
        #expect(mutations.isEmpty)
        let noAccess = AnchorDeviceCommandExecutor(controller: controller, context: context) { _, _ in
            throw RemindersSyncError.accessDenied
        }
        #expect(noAccess.execute(try command(.updateBlock, args), deviceID: device, generation: generation).errorCode == .protected)
        #expect(block.title == "Linked")
        let busy = AnchorDeviceCommandExecutor(controller: controller, context: context) { _, _ in
            throw RemindersSyncError.busy
        }
        #expect(busy.execute(try command(.updateBlock, args), deviceID: device, generation: generation).errorCode == .save)
        #expect(block.title == "Linked")
        #expect(apply(try command(.updateBlock, args)).status == .applied)
        #expect(mutations == [.update])
        #expect(block.title == "Renamed" && block.reminderExternalIdentifier == "local-owned-reminder")
        #expect(try context.fetchCount(FetchDescriptor<DivergenceEvent>()) == 0)

        let deleteArgs: [String: Any] = ["blockID": block.id.uuidString, "expectedUpdatedAt": timestamp(block.updatedAt)]
        block.externalEventKey = "calendar-import"
        try context.save()
        #expect(apply(try command(.deleteBlock, deleteArgs)).errorCode == .protected)
        #expect(mutations == [.update])
        block.externalEventKey = nil
        try context.save()
        #expect(apply(try command(.deleteBlock, deleteArgs)).errorCode == .protected)
        #expect(mutations == [.update, .delete])
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 1)
        refuseDeletion = false
        let deleted = apply(try command(.deleteBlock, deleteArgs))
        #expect(deleted.status == .applied && deleted.result?.affectedRecordIDs == [block.id])
        #expect(mutations == [.update, .delete, .delete])
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
        #expect(!String(decoding: try JSONEncoder().encode(deleted), as: UTF8.self).contains("local-owned-reminder"))
    }

    @Test("External deletion can be retried after a failed native commit without losing the block")
    func linkedDeletionCommitFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "fixture.store")
        let id = UUID()
        let updatedAt: Date
        do {
            let context = ModelContext(try AnchorStore.makeContainer(kind: .localOnly, url: url))
            let block = PlanBlock(id: id, title: "Linked", plannedStart: .now, plannedSeconds: 300)
            block.reminderExternalIdentifier = "test-reminder"
            context.insert(block)
            try context.save()
            updatedAt = block.updatedAt
        }
        let args: [String: Any] = ["blockID": id.uuidString, "expectedUpdatedAt": timestamp(updatedAt)]
        var externalPresent = true
        var attempts = 0
        let external: LinkedReminderMutationHandler = { snapshot, mutation in
            #expect(snapshot.id == id && mutation == .delete)
            attempts += 1
            externalPresent = false // A retry after ambiguous or successful removal is idempotent.
        }
        do {
            let configuration = ModelConfiguration(schema: AnchorStore.schema, url: url, allowsSave: false, cloudKitDatabase: .none)
            let context = ModelContext(try ModelContainer(for: AnchorStore.schema, configurations: configuration))
            context.autosaveEnabled = false
            let controller = FocusController(context: context)
            let result = AnchorDeviceCommandExecutor(controller: controller, context: context, linkedReminderMutation: external)
                .execute(try command(.deleteBlock, args), deviceID: device, generation: generation)
            #expect(result.errorCode == .save)
            #expect(!externalPresent && attempts == 1)
            #expect(try ModelContext(context.container).fetchCount(FetchDescriptor<PlanBlock>()) == 1)
        }
        let context = ModelContext(try AnchorStore.makeContainer(kind: .localOnly, url: url))
        let controller = FocusController(context: context)
        let retry = AnchorDeviceCommandExecutor(controller: controller, context: context, linkedReminderMutation: external)
            .execute(try command(.deleteBlock, args), deviceID: device, generation: generation)
        #expect(retry.status == .applied && attempts == 2)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("A stale reminder sync timestamp without a link does not block planner deletion")
    func staleReminderTimestamp() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let block = PlanBlock(title: "Former link", plannedStart: .now, plannedSeconds: 300)
        let originalStart = block.plannedStart
        block.reminderLastSyncedAt = .now
        context.insert(block)
        try context.save()
        let controller = FocusController(context: context)
        let executor = AnchorDeviceCommandExecutor(controller: controller, context: context)
        let update = try command(.updateBlock, ["blockID": block.id.uuidString, "expectedUpdatedAt": timestamp(block.updatedAt),
                                               "title": "Renamed former link", "plannedStart": timestamp(block.plannedStart),
                                               "plannedSeconds": 300, "kind": "focus", "flexibility": "flexible"])
        #expect(executor.execute(update, deviceID: device, generation: generation).status == .applied)
        #expect(block.title == "Renamed former link" && block.reminderExternalIdentifier == nil)
        #expect(block.plannedStart == originalStart)
        #expect(try context.fetchCount(FetchDescriptor<DivergenceEvent>()) == 0)
        let result = executor
            .execute(try command(.deleteBlock, ["blockID": block.id.uuidString, "expectedUpdatedAt": timestamp(block.updatedAt)]),
                     deviceID: device, generation: generation)
        #expect(result.status == .applied)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Read-only reminder policy allows local edits and deletion of legacy links")
    func readOnlyReminderCommands() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let block = PlanBlock(title: "Former link", plannedStart: .now, plannedSeconds: 300)
        let originalStart = block.plannedStart
        block.reminderExternalIdentifier = "legacy"
        block.reminderLastSyncedAt = .now
        context.insert(block)
        try context.save()
        let controller = FocusController(context: context)
        let executor = AnchorDeviceCommandExecutor(controller: controller, context: context,
                                                   linkedReminderMutation: RemindersSyncPolicy.keepChangesLocal)
        let update = try command(.updateBlock, ["blockID": block.id.uuidString, "expectedUpdatedAt": timestamp(block.updatedAt),
                                               "title": "Renamed former link", "plannedStart": timestamp(block.plannedStart),
                                               "plannedSeconds": 300, "kind": "focus", "flexibility": "flexible"])
        #expect(executor.execute(update, deviceID: device, generation: generation).status == .applied)
        #expect(block.title == "Renamed former link" && block.reminderExternalIdentifier == "legacy")
        #expect(block.plannedStart == originalStart)
        #expect(try context.fetchCount(FetchDescriptor<DivergenceEvent>()) == 0)
        let result = executor
            .execute(try command(.deleteBlock, ["blockID": block.id.uuidString, "expectedUpdatedAt": timestamp(block.updatedAt)]),
                     deviceID: device, generation: generation)
        #expect(result.status == .applied)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Recurring edits reconcile future derivatives and keep personalized occurrences")
    func recurringWrites() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        let executor = AnchorDeviceCommandExecutor(controller: controller, context: context)
        func apply(_ command: AnchorDeviceCommand) -> AnchorDeviceReceipt {
            executor.execute(command, deviceID: device, generation: generation)
        }
        let id = UUID()
        let day = Date().addingTimeInterval(86_400)
        var args: [String: Any] = ["templateID": id.uuidString, "title": "Test routine",
                                    "startMinutesFromMidnight": 540, "plannedSeconds": 1200,
                                    "kind": "routine", "flexibility": "fixed", "weekdayMask": 0,
                                    "day": timestamp(day), "timeZone": "UTC"]
        #expect(apply(try command(.createTemplate, args)).status == .applied)
        let template = try #require(context.fetch(FetchDescriptor<ScheduleTemplate>()).first)
        let original = try #require(context.fetch(FetchDescriptor<PlanBlock>()).first)
        original.isTemplateOverride = true
        let future = PlanBlock(template: template, day: day.addingTimeInterval(86_400))
        context.insert(future)
        try context.save()
        args.removeValue(forKey: "day")
        args["title"] = "Changed"
        args["expectedUpdatedAt"] = timestamp(template.updatedAt)
        #expect(apply(try command(.updateTemplate, args)).status == .applied)
        #expect(original.title == "Test routine")
        #expect(future.title == "Changed")
        #expect(apply(try command(.archiveTemplate, ["templateID": id.uuidString,
                                                      "expectedUpdatedAt": timestamp(template.updatedAt),
                                                      "timeZone": "UTC"])).status == .applied)
        #expect(template.isArchived)
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).map(\.id) == [original.id])
    }

    @Test("An interrupted execution has a durable receipt and never reclaims the command")
    func durableClaim() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let controller = FocusController(context: container.mainContext)
        let command = try command(.start, ["intent": "Private title must stay out of receipt", "minutes": 25])
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let spool = try AnchorDeviceReceiptSpool(owner: "test-owner", deviceID: device, base: base)
        let unconfirmed = AnchorDeviceReceipt(command: command, controller: controller)
        #expect(try spool.withExclusiveAccess { try spool.claim(unconfirmed) })
        let reopened = try AnchorDeviceReceiptSpool(owner: "test-owner", deviceID: device, base: base)
        #expect(try reopened.pending().receipts == [unconfirmed])
        #expect(try !reopened.withExclusiveAccess { try reopened.claim(unconfirmed) })
        let pendingFile = try #require(FileManager.default.contentsOfDirectory(at: reopened.pendingDirectory,
                                                                                 includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "json" })
        #expect(!String(decoding: try Data(contentsOf: pendingFile), as: UTF8.self).contains("Private title"))
        var applied = unconfirmed
        applied.status = .applied
        applied.errorCode = nil
        try reopened.withExclusiveAccess { try reopened.complete(applied) }
        #expect(try reopened.pending().receipts == [applied])
        try reopened.delivered(applied)
        #expect(try reopened.pending().receipts.isEmpty)
        #expect(try !reopened.withExclusiveAccess { try reopened.claim(unconfirmed) })
    }

    @Test("A cancelled local reservation is terminal and a corrupt receipt cannot block another")
    func cancelledReservationAndPoisonReceipt() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let controller = FocusController(context: container.mainContext)
        let first = try command(.start, ["intent": "Cancelled", "minutes": 25])
        let second = try command(.start, ["intent": "Other command", "minutes": 25])
        let third = try command(.start, ["intent": "Corrupt receipt", "minutes": 25])
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let spool = try AnchorDeviceReceiptSpool(owner: "test-owner", deviceID: device, base: base)
        let firstReceipt = AnchorDeviceReceipt(command: first, controller: controller)
        let secondReceipt = AnchorDeviceReceipt(command: second, controller: controller)
        let thirdReceipt = AnchorDeviceReceipt(command: third, controller: controller)
        let task = Task { @MainActor in
            try await spool.withExclusiveAccessAsync {
                #expect(try spool.claim(firstReceipt))
                let reopened = try AnchorDeviceReceiptSpool(owner: "test-owner", deviceID: device, base: base)
                #expect(throws: (any Error).self) { try reopened.pending() }
                try Task.checkCancellation()
            }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let corrupt = spool.pendingDirectory.appending(path: third.id.uuidString + ".json")
        try Data("{".utf8).write(to: corrupt)
        #expect(try spool.withExclusiveAccess { try spool.claim(secondReceipt) })
        let batch = try spool.pending()
        #expect(batch.hadIssue)
        #expect(Set(batch.receipts.map(\.commandID)) == [first.id, second.id])
        #expect(FileManager.default.fileExists(atPath: spool.quarantineDirectory.appending(path: third.id.uuidString + ".json").path))
        #expect(try !spool.withExclusiveAccess { try spool.claim(firstReceipt) })
        #expect(try !spool.withExclusiveAccess { try spool.claim(thirdReceipt) })
        #expect(controller.session == nil)
    }

    @Test("Only definite pre-execution rejection releases the marker for retry")
    func definiteClaimRejectionCanRetry() async throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        let requested = try command(.start, ["intent": "Retry fixture", "minutes": 25])
        let initial = AnchorDeviceReceipt(command: requested, controller: controller)
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let spool = try AnchorDeviceReceiptSpool(owner: "test-owner", deviceID: device, base: base)
        let executor = AnchorDeviceCommandExecutor(controller: controller, context: context)
        var claimCount = 0
        var executionCount = 0
        func execute() -> AnchorDeviceReceipt {
            executionCount += 1
            return executor.execute(requested, deviceID: device, generation: generation)
        }
        let rejected = NSError(domain: CKErrorDomain, code: CKError.Code.requestRateLimited.rawValue,
                               userInfo: [CKErrorRetryAfterKey: 30])
        await #expect(throws: (any Error).self) {
            try await spool.executeReserved(initial, authorize: { true }, claimRemotely: {
                claimCount += 1
                throw rejected
            }, apply: execute)
        }
        #expect(try spool.pending().receipts.isEmpty)
        #expect(executionCount == 0)
        let result = try await spool.executeReserved(initial, authorize: { true }, claimRemotely: {
            claimCount += 1
        }, apply: execute)
        #expect(result?.status == .applied)
        #expect(claimCount == 2)
        #expect(executionCount == 1)
        #expect(try await spool.executeReserved(initial, authorize: { true }, claimRemotely: {
            claimCount += 1
        }, apply: execute) == nil)
        #expect(executionCount == 1)
        #expect(try context.fetchCount(FetchDescriptor<FocusSession>()) == 1)
        #expect(controller.end())

        let ambiguousCommand = try command(.start, ["intent": "Other fixture", "minutes": 25])
        let ambiguous = AnchorDeviceReceipt(command: ambiguousCommand, controller: controller)
        let lostReply = NSError(domain: CKErrorDomain, code: CKError.Code.networkFailure.rawValue)
        await #expect(throws: (any Error).self) {
            try await spool.executeReserved(ambiguous, authorize: { true }, claimRemotely: {
                throw lostReply
            }, apply: execute)
        }
        #expect(try spool.pending().receipts.contains(ambiguous))
        #expect(try await spool.executeReserved(ambiguous, authorize: { true }, claimRemotely: {}, apply: execute) == nil)
        #expect(executionCount == 1)

        let preclaim = try command(.start, ["intent": "Account check fixture", "minutes": 25])
        let preclaimReceipt = AnchorDeviceReceipt(command: preclaim, controller: controller)
        let accountError = NSError(domain: CKErrorDomain, code: CKError.Code.notAuthenticated.rawValue)
        await #expect(throws: (any Error).self) {
            try await spool.executeReserved(preclaimReceipt, authorize: { throw accountError }, claimRemotely: {
                Issue.record("An unauthorized device must never claim")
            }, apply: execute)
        }
        #expect(try !spool.pending().receipts.contains(preclaimReceipt))
        let authorizedLater = try await spool.executeReserved(preclaimReceipt, authorize: { true }, claimRemotely: {}, apply: {
            executor.execute(preclaim, deviceID: device, generation: generation)
        })
        #expect(authorizedLater?.status == .applied)
        #expect(controller.end())

        let revoked = try command(.start, ["intent": "Revoked fixture", "minutes": 25])
        let revokedReceipt = AnchorDeviceReceipt(command: revoked, controller: controller)
        var isAuthorized = true
        let skipped = try await spool.executeReserved(revokedReceipt, authorize: { isAuthorized }, claimRemotely: {
            isAuthorized = false
        }, apply: execute)
        #expect(skipped?.status == .unconfirmed)
        #expect(try spool.pending().receipts.contains(revokedReceipt))
        #expect(try await spool.executeReserved(revokedReceipt, authorize: { true }, claimRemotely: {}, apply: execute) == nil)
        #expect(executionCount == 1)
    }

    @Test("Past-day materialization cannot insert historical planned blocks")
    func refusesPastMaterialization() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        context.insert(ScheduleTemplate(title: "Recurring", startMinutesFromMidnight: 540, plannedSeconds: 600))
        try context.save()
        let oldDay = Date().addingTimeInterval(-86_400 * 3)
        let result = AnchorDeviceCommandExecutor(controller: controller, context: context)
            .execute(try command(.materializeDay, ["day": timestamp(oldDay), "timeZone": "UTC"]),
                     deviceID: device, generation: generation)
        #expect(result.errorCode == .protected)
        #expect(try context.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
    }

    @Test("Restored preferences cannot grant consent to a different physical device")
    func restoredConsentIsDeviceBound() throws {
        let consent = AnchorDeviceConsent(owner: "test-owner", generation: generation, deviceID: device)
        let data = try JSONEncoder().encode(consent)
        #expect(AnchorDeviceConsent.restored(from: data, localID: device) == consent)
        #expect(AnchorDeviceConsent.restored(from: data, localID: UUID()) == nil)
        #expect(AnchorDeviceConsent.restored(from: data, localID: nil) == nil)
    }

    @Test("Aggregate computer-presence writes do not block a timer command")
    func flushesAutomaticPresenceOnly() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        let presence = MachineActivityDay(day: .now, activeSeconds: 10)
        context.insert(presence)
        let result = AnchorDeviceCommandExecutor(controller: controller, context: context)
            .execute(try command(.start, ["intent": "Test", "minutes": 25]), deviceID: device, generation: generation)
        #expect(result.status == .applied)
        #expect(try context.fetchCount(FetchDescriptor<MachineActivityDay>()) == 1)
        #expect(controller.end())
    }

    @Test("Rejected command cannot roll back pending native edits")
    func protectsUnsavedEdits() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let context = container.mainContext
        let controller = FocusController(context: context)
        let block = PlanBlock(title: "Unsaved owner edit", plannedStart: .now, plannedSeconds: 600)
        context.insert(block)
        let command = try command(.deleteBlock, ["blockID": UUID().uuidString, "expectedUpdatedAt": timestamp(.now)],
                                  consent: UUID())
        let receipt = AnchorDeviceCommandExecutor(controller: controller, context: context)
            .execute(command, deviceID: device, generation: generation)
        #expect(receipt.errorCode == .consent)
        #expect(context.hasChanges)
        #expect(try context.fetch(FetchDescriptor<PlanBlock>()).map(\.id) == [block.id])
    }
}
#endif
