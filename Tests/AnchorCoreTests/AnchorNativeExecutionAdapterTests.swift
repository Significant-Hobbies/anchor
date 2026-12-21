#if !os(watchOS)
import Foundation
import SwiftData
import Testing

@testable import AnchorCore

@Suite("Signed device fallback native commands")
@MainActor
struct AnchorNativeExecutionAdapterTests {
    private struct Fixture {
        let container: ModelContainer
        let controller: FocusController
        let spool: AnchorDeviceReceiptSpool
        let device = UUID()
        let generation = UUID()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        @MainActor init() throws {
            container = try AnchorStore.makeContainer(kind: .inMemory)
            controller = FocusController(context: container.mainContext)
            spool = try AnchorDeviceReceiptSpool(owner: "synthetic-owner", deviceID: device, base: root)
        }

        @MainActor var adapter: AnchorNativeExecutionAdapter {
            AnchorNativeExecutionAdapter(context: container.mainContext, controller: controller,
                deviceID: device, generation: generation, spool: spool)
        }

        func clean() { try? FileManager.default.removeItem(at: root) }
    }

    private func json(_ values: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), as: UTF8.self)
    }

    private func object(_ value: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }

    private func command(_ action: AnchorDeviceCommand.Action, id: UUID = UUID(),
                         sessionID: UUID? = nil, args: [String: Any] = [:], confirm: Bool = true) throws -> String {
        try json(["id": id.uuidString, "action": action.rawValue,
                  "expectedSessionID": sessionID?.uuidString as Any? ?? NSNull(), "args": args, "confirm": confirm])
    }

    private func timestamp(_ value: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: value)
    }

    private func call(_ fixture: Fixture, _ args: String, tool: String = "anchor_execute_command",
                      expiresAt: Date = .now.addingTimeInterval(120), allowed: Bool = true) -> AnchorNativeExecutionResult {
        fixture.adapter.execute(tool: tool, argsJSON: args, expiresAt: expiresAt, authorized: { allowed })
    }

    private func applied(_ value: AnchorNativeExecutionResult) throws -> [String: Any] {
        guard case .applied(let json) = value else { throw AnchorCommandError.save }
        #expect(json.utf8.count <= 12_000)
        let result = try object(json)
        #expect(result["status"] as? String == "applied")
        #expect(result["errorCode"] is NSNull)
        return result
    }

    private func read(_ value: AnchorNativeExecutionResult) throws -> [String: Any] {
        guard case .read(let json) = value else { throw AnchorCommandError.save }
        return try object(json)
    }

    @Test("Strict confirmation, expiry, store and device-consent gates keep invalid requests inert")
    func strictBoundary() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        #expect(!AnchorNativeExecutionAdapter.mayUseStore(fixture.container))
        #expect(AnchorNativeExecutionAdapter.generation(for: String(repeating: "a", count: 64))?.uuidString == "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
        #expect(AnchorNativeExecutionAdapter.generation(for: String(repeating: "A", count: 64)) == nil)
        #expect(AnchorNativeExecutionAdapter.generation(for: "short") == nil)
        let state = try read(call(fixture, "{}", tool: "anchor_get_native_state"))
        #expect(Set(state.keys) == ["activeSessionID", "sessionState", "capturePresented", "capabilities"])
        #expect(state["activeSessionID"] is NSNull && state["sessionState"] as? String == "idle")
        #expect(state["capabilities"] as? [String] == AnchorDeviceCommand.Action.allCases.map(\.rawValue))
        let start = try command(.start, args: ["intent": "Fixture", "minutes": 20])
        #expect(call(fixture, start, allowed: false) == .rejected("consent_changed"))
        #expect(call(fixture, start, expiresAt: .now.addingTimeInterval(-1)) == .rejected("expired"))
        #expect(call(fixture, start, expiresAt: .now.addingTimeInterval(400)) == .rejected("expired"))
        #expect(call(fixture, start, tool: "unknown") == .rejected("invalid_arguments"))
        #expect(call(fixture, "{\"notes\":\"private\"}", tool: "anchor_get_native_state") == .rejected("invalid_arguments"))
        #expect(call(fixture, try command(.start, args: ["intent": "Fixture", "minutes": 20], confirm: false)) == .rejected("invalid_arguments"))
        #expect(call(fixture, try command(.start, args: ["intent": "Fixture", "minutes": 20, "notes": "Private"])) == .rejected("invalid_arguments"))
        var bad = try object(start)
        bad.removeValue(forKey: "expectedSessionID")
        #expect(call(fixture, try json(bad)) == .rejected("invalid_arguments"))
        bad = try object(start)
        bad["confirm"] = 1
        #expect(call(fixture, try json(bad)) == .rejected("invalid_arguments"))
        bad = try object(start)
        bad["targetDeviceID"] = UUID().uuidString
        #expect(call(fixture, try json(bad)) == .rejected("invalid_arguments"))
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<FocusSession>()) == 0)
        #expect(try fixture.spool.pending().receipts.isEmpty)
    }

    @Test("Native focus receipts preserve capture safeguards and cannot replay through either transport")
    func focusLifecycle() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let id = UUID()
        let body = ["intent": "Private fixture intent", "minutes": 20] as [String: Any]
        let start = try command(.start, id: id, args: body)
        let started = try applied(call(fixture, start))
        #expect(started["id"] as? String == id.uuidString && started["sessionState"] as? String == "running")
        #expect(!String(describing: started).contains("Private fixture intent"))
        let sessionID = try #require((started["sessionID"] as? String).flatMap(UUID.init(uuidString:)))
        let state = try read(call(fixture, "{}", tool: "anchor_get_native_state"))
        #expect(state["activeSessionID"] as? String == sessionID.uuidString)
        #expect(state["sessionState"] as? String == "running")
        let reopened = try AnchorDeviceReceiptSpool(owner: "synthetic-owner", deviceID: fixture.device, base: fixture.root)
        #expect(try reopened.pending().receipts.isEmpty)
        let direct = AnchorDeviceCommand(id: id, targetDeviceID: fixture.device, consentGeneration: UUID(), action: .start,
            issuedAt: .now, expiresAt: .now.addingTimeInterval(100), expectedSessionID: nil,
            args: try AnchorDeviceCommand.Arguments.decode(try json(body), action: .start))
        let initial = AnchorDeviceReceipt(command: direct, controller: fixture.controller)
        #expect(try !reopened.withExclusiveAccess { try reopened.claim(initial) })
        #expect(call(fixture, start) == .indeterminate("execution_unconfirmed"))
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<FocusSession>()) == 1)
        let capture = try applied(call(fixture, try command(.capture, sessionID: sessionID)))
        #expect(capture["capturePresented"] as? Bool == true)
        let draft = UUID()
        fixture.controller.reportCaptureDraft(draft, hasContent: true)
        let refused = call(fixture, try command(.dismissCapture, sessionID: sessionID))
        guard case .rejected("protected_record", let json?) = refused else { throw AnchorCommandError.protected }
        #expect(try object(json)["capturePresented"] as? Bool == true)
        fixture.controller.reportCaptureDraft(draft, hasContent: false)
        _ = try applied(call(fixture, try command(.dismissCapture, sessionID: sessionID)))
        #expect(try applied(call(fixture, try command(.pause, sessionID: sessionID)))["sessionState"] as? String == "paused")
        #expect(try applied(call(fixture, try command(.resume, sessionID: sessionID)))["capturePresented"] as? Bool == true)
        _ = try applied(call(fixture, try command(.dismissCapture, sessionID: sessionID)))
        _ = try applied(call(fixture, try command(.extend, sessionID: sessionID, args: ["minutes": 1])))
        #expect(fixture.controller.session?.plannedSeconds == 1260)
        let ended = try applied(call(fixture, try command(.end, sessionID: sessionID, args: ["reason": "endedEarly"])))
        #expect(ended["sessionID"] as? String == sessionID.uuidString && ended["sessionState"] as? String == "finished")
        #expect(try read(call(fixture, "{}", tool: "anchor_get_native_state"))["sessionState"] as? String == "idle")
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<Distraction>()) == 0)
        #expect(try reopened.pending().receipts.isEmpty)
        let reservations = try FileManager.default.contentsOfDirectory(at: reopened.fallbackDirectory, includingPropertiesForKeys: nil)
        #expect(reservations.filter { $0.pathExtension == "json" }.count == 9)
        for file in reservations where file.pathExtension == "json" {
            #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("Private fixture intent"))
        }
    }

    @Test("Exact committed planner reads provide a safe millisecond precondition for native edits")
    func plannerRoundTrip() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let id = UUID()
        let blockedCommandID = UUID()
        var body: [String: Any] = ["blockID": id.uuidString, "title": "Fixture block", "plannedStart": timestamp(.now.addingTimeInterval(3600)),
                                   "plannedSeconds": 600, "kind": "focus", "flexibility": "flexible"]
        let direct = AnchorDeviceCommand(id: blockedCommandID, targetDeviceID: fixture.device, consentGeneration: UUID(), action: .createBlock,
            issuedAt: .now, expiresAt: .now.addingTimeInterval(100), expectedSessionID: nil,
            args: try AnchorDeviceCommand.Arguments.decode(try json(body), action: .createBlock))
        let initial = AnchorDeviceReceipt(command: direct, controller: fixture.controller)
        try fixture.spool.withExclusiveAccess {
            let fallback = try command(.createBlock, id: blockedCommandID, args: body)
            #expect(call(fixture, fallback) == .indeterminate("execution_unconfirmed"))
        }
        try fixture.spool.withExclusiveAccess {
            let reserved = try fixture.spool.claim(initial)
            let fallback = try command(.createBlock, id: blockedCommandID, args: body)
            #expect(reserved)
            #expect(call(fixture, fallback) == .indeterminate("execution_unconfirmed"))
            let count = try fixture.container.mainContext.fetchCount(FetchDescriptor<PlanBlock>())
            #expect(count == 0)
        }
        #expect(call(fixture, try command(.createBlock, id: blockedCommandID, args: body)) == .indeterminate("execution_unconfirmed"))
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
        let created = try applied(call(fixture, try command(.createBlock, args: body)))
        #expect((created["result"] as? [String: Any])?["affectedRecordIDs"] as? [String] == [id.uuidString])
        let block = try #require(fixture.container.mainContext.fetch(FetchDescriptor<PlanBlock>()).first)
        block.details = "Local private fixture details"
        try fixture.container.mainContext.save()
        let query = try json(["id": id.uuidString])
        let snapshot = try read(call(fixture, query, tool: "anchor_get_native_plan_block"))
        #expect(Set(snapshot.keys) == ["id", "version", "expectedUpdatedAt", "data"])
        let fields = try #require(snapshot["data"] as? [String: Any])
        #expect(Set(fields.keys) == ["title", "plannedStart", "plannedSeconds", "kindRaw", "flexibilityRaw", "stateRaw", "updatedAt", "projectID", "templateID", "templateOccurrenceDay", "isTemplateOverride"])
        #expect(!String(describing: snapshot).contains("Local private fixture details"))
        #expect(snapshot["version"] as? String == fields["updatedAt"] as? String)
        #expect(snapshot["expectedUpdatedAt"] as? String == snapshot["version"] as? String)
        #expect(call(fixture, try json(["id": id.uuidString, "includeNotes": true]), tool: "anchor_get_native_plan_block") == .rejected("invalid_arguments"))
        block.details = "Unsaved private edit"
        #expect(call(fixture, query, tool: "anchor_get_native_plan_block") == .rejected("unsaved_local_edits"))
        fixture.container.mainContext.rollback()
        body["title"] = "Updated"
        body["expectedUpdatedAt"] = timestamp(.now.addingTimeInterval(-300))
        guard case .rejected("record_changed", _) = call(fixture, try command(.updateBlock, args: body)) else { throw AnchorCommandError.stale }
        body["expectedUpdatedAt"] = snapshot["expectedUpdatedAt"]
        _ = try applied(call(fixture, try command(.updateBlock, args: body)))
        let updated = try read(call(fixture, query, tool: "anchor_get_native_plan_block"))
        #expect((updated["data"] as? [String: Any])?["title"] as? String == "Updated")
        _ = try applied(call(fixture, try command(.deleteBlock, args: ["blockID": id.uuidString, "expectedUpdatedAt": try #require(updated["expectedUpdatedAt"] as? String)])))
        #expect(call(fixture, query, tool: "anchor_get_native_plan_block") == .rejected("reference_missing"))
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<PlanBlock>()) == 0)
        #expect(try fixture.spool.pending().receipts == [initial])
    }

    @Test("Large native planner receipts respect the bounded JSON envelope without losing the count")
    func boundedCopyReceipt() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let source = calendar.startOfDay(for: Date().addingTimeInterval(2 * 86_400))
        let target = source.addingTimeInterval(86_400)
        for index in 0..<260 {
            fixture.container.mainContext.insert(PlanBlock(title: "Synthetic \(index)",
                plannedStart: source.addingTimeInterval(Double(index * 60 + 8 * 3600)), plannedSeconds: 60))
        }
        try fixture.container.mainContext.save()
        let copy = try applied(call(fixture, try command(.copyDay, args: ["sourceDay": timestamp(source), "targetDay": timestamp(target), "timeZone": "UTC"])))
        let affected = try #require(copy["result"] as? [String: Any])
        #expect(affected["affectedRecordCount"] as? Int == 260)
        #expect((affected["affectedRecordIDs"] as? [String])?.count == 250)
        #expect(try fixture.container.mainContext.fetchCount(FetchDescriptor<PlanBlock>()) == 520)
    }
}
#endif
