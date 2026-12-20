#if !os(watchOS)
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
        #expect(try reopened.pending() == [unconfirmed])
        #expect(try !reopened.withExclusiveAccess { try reopened.claim(unconfirmed) })
        let pendingFile = try #require(FileManager.default.contentsOfDirectory(at: reopened.pendingDirectory,
                                                                                 includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "json" })
        #expect(!String(decoding: try Data(contentsOf: pendingFile), as: UTF8.self).contains("Private title"))
        var applied = unconfirmed
        applied.status = .applied
        applied.errorCode = nil
        try reopened.withExclusiveAccess { try reopened.complete(applied) }
        #expect(try reopened.pending() == [applied])
        try reopened.delivered(applied)
        #expect(try reopened.pending().isEmpty)
        #expect(try !reopened.withExclusiveAccess { try reopened.claim(unconfirmed) })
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
