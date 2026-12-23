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

        @MainActor init(persistentFixture: Bool = false) throws {
            if persistentFixture {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                container = try AnchorStore.makeContainer(kind: .localOnly, url: root.appending(path: "anchor.store"))
            } else {
                container = try AnchorStore.makeContainer(kind: .inMemory)
            }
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
    @Test("Bounded native record reads expose only committed public fields and exact versions")
    func nativeRecords() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let context = fixture.container.mainContext
        let project = Project(name: "Fixture project", notes: "PRIVATE-PROJECT-NOTE")
        let tag = SavedTag(name: "Fixture tag")
        let goal = Goal(title: "Fixture goal", notes: "PRIVATE-GOAL-NOTE")
        let session = FocusSession(goal: goal, intent: "Fixture session", project: project,
            notes: "PRIVATE-SESSION-NOTE", tagIDStrings: [tag.id.uuidString, "PRIVATE-LEGACY-TAG"], plannedSeconds: 600)
        session.state = .finished
        session.runningSince = nil
        session.endedAt = .now
        let distraction = Distraction(note: "PRIVATE-DISTRACTION-NOTE", session: session)
        distraction.keywords = ["PRIVATE-KEYWORD"]
        context.insert(project); context.insert(tag); context.insert(goal); context.insert(session); context.insert(distraction)
        context.insert(SavedTag(name: "Another tag"))
        try context.save()
        let block = PlanBlock(title: "Fixture block", details: "PRIVATE-BLOCK-DETAILS", plannedStart: .now, plannedSeconds: 300)
        let template = ScheduleTemplate(title: "Fixture template", details: "PRIVATE-TEMPLATE-DETAILS", startMinutesFromMidnight: 60, plannedSeconds: 300)
        let completion = HabitCompletion(habitID: template.id, day: .now)
        let confirmation = DayPlanConfirmation(day: .now, decision: .usual, baselineRevision: "PRIVATE-BASELINE")
        let preferences = AnchorPreferences()
        let machine = MachineActivityDay(day: .now, activeSeconds: 10, trackedSeconds: 5)
        let divergence = DivergenceEvent(blockID: block.id, kind: .unknown, note: "PRIVATE-DIVERGENCE-NOTE")
        context.insert(block); context.insert(template); context.insert(completion); context.insert(confirmation)
        context.insert(preferences); context.insert(machine); context.insert(divergence)
        try context.save()
        let tool = "anchor_get_native_records"
        func exact(_ kind: String, _ id: UUID) throws -> [String: Any] {
            let outcome = call(fixture, try json(["kind": kind, "id": id.uuidString]), tool: tool)
            guard case .read(let raw) = outcome else { throw AnchorCommandError.save }
            #expect(!raw.contains("PRIVATE-"))
            let result = try object(raw)
            #expect(result["nextOffset"] is NSNull)
            return try #require((result["records"] as? [[String: Any]])?.first)
        }
        let row = try exact("focusSession", session.id)
        let fields = try #require(row["data"] as? [String: Any])
        #expect(fields["goalID"] as? String == goal.id.uuidString)
        #expect(fields["projectID"] as? String == project.id.uuidString)
        #expect(fields["tagIDStrings"] as? [String] == [tag.id.uuidString])
        #expect((row["version"] as? String)?.count == 64)
        #expect(try exact("distraction", distraction.id)["id"] as? String == distraction.id.uuidString)
        #expect(try exact("project", project.id)["id"] as? String == project.id.uuidString)
        #expect(try exact("goal", goal.id)["id"] as? String == goal.id.uuidString)
        let remainingKinds: [(String, UUID)] = [("planBlock", block.id), ("scheduleTemplate", template.id),
            ("habitCompletion", completion.id), ("dayPlanConfirmation", confirmation.id), ("preferences", preferences.id),
            ("machineActivityDay", machine.id), ("divergenceEvent", divergence.id)]
        for (kind, id) in remainingKinds { #expect(try exact(kind, id)["id"] as? String == id.uuidString) }
        let page = try read(call(fixture, try json(["kind": "savedTag", "limit": 1]), tool: tool))
        #expect((page["records"] as? [[String: Any]])?.count == 1)
        #expect(page["nextOffset"] as? Int == 1)
        let second = try read(call(fixture, try json(["kind": "savedTag", "limit": 1, "offset": 1]), tool: tool))
        #expect((second["records"] as? [[String: Any]])?.count == 1)
        #expect(second["nextOffset"] is NSNull)
        #expect(call(fixture, try json(["kind": "focusSession"]), tool: tool) == .rejected("invalid_arguments"))
        let interval = try read(call(fixture, try json(["kind": "focusSession", "from": timestamp(.now.addingTimeInterval(-60)),
            "to": timestamp(.now.addingTimeInterval(60))]), tool: tool))
        #expect((interval["records"] as? [[String: Any]])?.count == 1)
        #expect(call(fixture, try json(["kind": "distraction", "id": UUID().uuidString]), tool: tool) == .rejected("reference_missing"))
        #expect(call(fixture, try json(["kind": "savedTag", "limit": 21]), tool: tool) == .rejected("invalid_arguments"))
        #expect(call(fixture, try json(["kind": "distraction", "id": distraction.id.uuidString, "notes": true]), tool: tool) == .rejected("invalid_arguments"))
        #expect(call(fixture, try json(["kind": "behaviorProfile"]), tool: tool) == .rejected("invalid_arguments"))
        for index in 0..<20 { context.insert(SavedTag(name: "Long \(index) " + String(repeating: "x", count: 1_200))) }
        let huge = SavedTag(name: String(repeating: "x", count: 12_000))
        try context.save()
        let bounded = try read(call(fixture, try json(["kind": "savedTag", "limit": 20]), tool: tool))
        let returned = try #require((bounded["records"] as? [[String: Any]])?.count)
        #expect(returned > 0 && returned < 20)
        #expect(bounded["nextOffset"] as? Int == returned)
        context.insert(huge)
        try context.save()
        #expect(call(fixture, try json(["kind": "savedTag", "id": huge.id.uuidString]), tool: tool) == .rejected("protected_record"))
        tag.name = "Unsaved"
        #expect(call(fixture, try json(["kind": "savedTag"]), tool: tool) == .rejected("unsaved_local_edits"))
        context.rollback()
    }

    @Test("Three Things commands reuse native day keys and reject stale, closed and duplicate requests")
    func threeThings() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let day = DailyChecklist.dateKey(for: .now)
        let parts = day.split(separator: "-").compactMap { Int($0) }
        let isoDay = String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2])
        let store = ThreeThingsStore(container: fixture.container)
        let original = try #require(try store.load(days: [day])[day])
        _ = try store.saveTitles([0: "Native priority"], from: original)
        let args = try json(["day": isoDay])
        let first = try read(call(fixture, args, tool: "anchor_get_three_things"))
        #expect(first["day"] as? String == isoDay)
        let items = try #require(first["things"] as? [[String: Any]])
        #expect(items.count == 1 && items[0]["title"] as? String == "Native priority")
        let version = try #require(first["version"] as? String)
        let update = try command(.setThreeThingTitle, args: ["dayKey": isoDay, "slot": 0, "title": "Changed priority", "expectedVersion": version])
        _ = try applied(call(fixture, update))
        #expect(call(fixture, update) == .indeterminate("execution_unconfirmed"))
        let stale = call(fixture, try command(.setThreeThingDone, args: ["dayKey": isoDay, "slot": 0, "checked": true, "expectedVersion": version]))
        guard case .rejected(let code, _) = stale else { throw AnchorCommandError.save }
        #expect(code == "record_changed")
        let changed = try read(call(fixture, args, tool: "anchor_get_three_things"))
        let changedVersion = try #require(changed["version"] as? String)
        _ = try applied(call(fixture, try command(.setThreeThingDone, args: ["dayKey": isoDay, "slot": 0, "checked": true, "expectedVersion": changedVersion])))
        #expect(try store.load(days: [day])[day]?.things[0]?.isDone == true)
        let final = try read(call(fixture, args, tool: "anchor_get_three_things"))
        let finalVersion = try #require(final["version"] as? String)
        _ = try applied(call(fixture, try command(.setThreeThingTitle, args: ["dayKey": isoDay, "slot": 0, "title": "", "expectedVersion": finalVersion])))
        #expect(try store.load(days: [day])[day]?.things.isEmpty == true)
        #expect(call(fixture, try json(["day": "2026-02-30"]), tool: "anchor_get_three_things") == .rejected("invalid_arguments"))
        #expect(AnchorNativeRecords.nativeDayKey("2026-01-05") == "2026-1-5")
        let sample = ThreeThingsDay(dateKey: "2026-1-5")
        #expect(AnchorNativeRecords.threeThingsSnapshot(sample)["day"] as? String == "2026-01-05")
        let tomorrowDate = try #require(Calendar.current.date(byAdding: .day, value: 1, to: .now))
        let tomorrow = DailyChecklist.dateKey(for: tomorrowDate)
        let tomorrowParts = tomorrow.split(separator: "-").compactMap { Int($0) }
        let tomorrowISO = String(format: "%04d-%02d-%02d", tomorrowParts[0], tomorrowParts[1], tomorrowParts[2])
        let tomorrowSnapshot = try read(call(fixture, try json(["day": tomorrowISO]), tool: "anchor_get_three_things"))
        let tomorrowVersion = try #require(tomorrowSnapshot["version"] as? String)
        _ = try applied(call(fixture, try command(.setThreeThingTitle, args: ["dayKey": tomorrowISO, "slot": 0,
            "title": "Tomorrow priority", "expectedVersion": tomorrowVersion])))
        let tomorrowChanged = try read(call(fixture, try json(["day": tomorrowISO]), tool: "anchor_get_three_things"))
        let tomorrowChangedVersion = try #require(tomorrowChanged["version"] as? String)
        let invalidComplete = call(fixture, try command(.setThreeThingDone, args: ["dayKey": tomorrowISO, "slot": 0,
            "checked": true, "expectedVersion": tomorrowChangedVersion]))
        guard case .rejected(let tomorrowCode, _) = invalidComplete else { throw AnchorCommandError.save }
        #expect(tomorrowCode == "protected_record")
        let old = call(fixture, try command(.setThreeThingTitle, args: ["dayKey": "2020-01-01", "slot": 0, "title": "Old", "expectedVersion": version]))
        guard case .rejected(let oldCode, _) = old else { throw AnchorCommandError.save }
        #expect(oldCode == "protected_record")
    }

    @Test("Finished history metadata changes keep private note content and reject stale or unknown references")
    func historyMetadata() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let context = fixture.container.mainContext
        let project = Project(name: "Project")
        let tag = SavedTag(name: "Tag")
        let session = FocusSession(goal: nil, intent: "Initial", notes: "PRIVATE-SESSION-NOTE", tagIDStrings: ["PRIVATE-LEGACY-TAG"], plannedSeconds: 600)
        session.state = .finished
        session.runningSince = nil
        session.endedAt = .now
        let distraction = Distraction(note: "PRIVATE-DISTRACTION-NOTE", session: session)
        distraction.privateKeywords = ["PRIVATE-KEYWORD"]
        context.insert(project); context.insert(tag); context.insert(session); context.insert(distraction)
        try distraction.persistPrivateContent(in: context)
        try context.save()
        func version(_ kind: String, _ id: UUID) throws -> String {
            let response = try read(call(fixture, try json(["kind": kind, "id": id.uuidString]), tool: "anchor_get_native_records"))
            return try #require((response["records"] as? [[String: Any]])?.first?["version"] as? String)
        }
        let sessionVersion = try version("focusSession", session.id)
        let edit = try command(.updateSessionMetadata, args: ["sessionID": session.id.uuidString, "intent": "Revised",
            "projectID": project.id.uuidString, "tagIDStrings": [tag.id.uuidString], "expectedVersion": sessionVersion])
        _ = try applied(call(fixture, edit))
        #expect(call(fixture, edit) == .indeterminate("execution_unconfirmed"))
        let fresh = ModelContext(fixture.container)
        let loaded = try #require(try fresh.fetch(FetchDescriptor<FocusSession>()).first)
        #expect(loaded.intent == "Revised" && loaded.project?.id == project.id && loaded.tagIDStrings == [tag.id.uuidString, "PRIVATE-LEGACY-TAG"])
        #expect(loaded.notes == "PRIVATE-SESSION-NOTE")
        let stale = call(fixture, try command(.updateSessionMetadata, args: ["sessionID": session.id.uuidString, "intent": "Old",
            "tagIDStrings": [], "expectedVersion": sessionVersion]))
        guard case .rejected(let staleCode, _) = stale else { throw AnchorCommandError.save }
        #expect(staleCode == "record_changed")
        // Already-assigned archived metadata may be retained, but new
        // archived assignments must be rejected.
        project.archivedAt = .now
        tag.archivedAt = .now
        let otherProject = Project(name: "Other archived")
        otherProject.archivedAt = .now
        let otherTag = SavedTag(name: "Other archived tag")
        otherTag.archivedAt = .now
        context.insert(otherProject); context.insert(otherTag)
        try context.save()
        _ = try applied(call(fixture, try command(.updateSessionMetadata, args: ["sessionID": session.id.uuidString,
            "intent": "Retain archived", "projectID": project.id.uuidString, "tagIDStrings": [tag.id.uuidString],
            "expectedVersion": version("focusSession", session.id)])))
        let badProject = call(fixture, try command(.updateSessionMetadata, args: ["sessionID": session.id.uuidString,
            "intent": "No", "projectID": otherProject.id.uuidString, "tagIDStrings": [tag.id.uuidString],
            "expectedVersion": version("focusSession", session.id)]))
        guard case .rejected(let projectCode, _) = badProject else { throw AnchorCommandError.save }
        #expect(projectCode == "reference_missing")
        let badArchivedTag = call(fixture, try command(.updateSessionMetadata, args: ["sessionID": session.id.uuidString,
            "intent": "No", "tagIDStrings": [otherTag.id.uuidString], "expectedVersion": version("focusSession", session.id)]))
        guard case .rejected(let tagCode, _) = badArchivedTag else { throw AnchorCommandError.save }
        #expect(tagCode == "reference_missing")
        _ = try applied(call(fixture, try command(.updateSessionMetadata, args: ["sessionID": session.id.uuidString,
            "intent": "", "tagIDStrings": [], "expectedVersion": version("focusSession", session.id)])))
        let cleared = try #require(try ModelContext(fixture.container).fetch(FetchDescriptor<FocusSession>()).first)
        #expect(cleared.project == nil && cleared.intent.isEmpty && cleared.tagIDStrings == ["PRIVATE-LEGACY-TAG"])
        #expect(cleared.notes == "PRIVATE-SESSION-NOTE")
        tag.archivedAt = nil
        try context.save()
        let distractionVersion = try version("distraction", distraction.id)
        let update = try command(.updateDistractionMetadata, args: ["distractionID": distraction.id.uuidString,
            "tagIDStrings": [tag.id.uuidString], "distractionKind": "otherWork", "handled": true, "expectedVersion": distractionVersion])
        _ = try applied(call(fixture, update))
        let refreshed = ModelContext(fixture.container)
        let loadedDistraction = try #require(try refreshed.fetch(FetchDescriptor<Distraction>()).first)
        #expect(loadedDistraction.kind == .otherWork && loadedDistraction.kindIsUserSet && loadedDistraction.kindConfidence == 1)
        #expect(loadedDistraction.isHandled && loadedDistraction.tagIDStrings == [tag.id.uuidString])
        #expect(loadedDistraction.privateNote == "PRIVATE-DISTRACTION-NOTE" && loadedDistraction.privateKeywords == ["PRIVATE-KEYWORD"])
        _ = try applied(call(fixture, try command(.updateDistractionMetadata, args: ["distractionID": distraction.id.uuidString,
            "tagIDStrings": [tag.id.uuidString], "handled": false, "expectedVersion": version("distraction", distraction.id)])))
        let unhandled = try #require(try ModelContext(fixture.container).fetch(FetchDescriptor<Distraction>()).first)
        #expect(!unhandled.isHandled && unhandled.kind == .otherWork && unhandled.kindIsUserSet && unhandled.kindConfidence == 1)
        let current = try version("distraction", distraction.id)
        let bad = call(fixture, try command(.updateDistractionMetadata, args: ["distractionID": distraction.id.uuidString,
            "tagIDStrings": [UUID().uuidString], "handled": false, "expectedVersion": current]))
        guard case .rejected(let badCode, _) = bad else { throw AnchorCommandError.save }
        #expect(badCode == "reference_missing")
    }

    @Test("Metadata commands refuse to edit running or paused sessions and their distractions")
    func activeHistoryProtected() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let context = fixture.container.mainContext
        _ = try applied(call(fixture, try command(.start, args: ["intent": "Active fixture", "minutes": 10])))
        let active = try #require(fixture.controller.session)
        let distraction = Distraction(note: "Private", session: active)
        context.insert(distraction)
        try context.save()
        for shouldPause in [false, true] {
            if shouldPause { fixture.controller.pause() }
            let metadata = call(fixture, try command(.updateSessionMetadata, args: ["sessionID": active.id.uuidString,
                "intent": "Forbidden edit", "tagIDStrings": [], "expectedVersion": String(repeating: "a", count: 64)]))
            let distractionMetadata = call(fixture, try command(.updateDistractionMetadata, args: ["distractionID": distraction.id.uuidString,
                "tagIDStrings": [], "handled": true, "expectedVersion": String(repeating: "a", count: 64)]))
            for result in [metadata, distractionMetadata] {
                guard case .rejected(let code, _) = result else { throw AnchorCommandError.save }
                #expect(code == "session_state_changed")
            }
            #expect(active.intent == "Active fixture" && !distraction.isHandled)
        }
    }

    @Test("Structured checklist commands preserve private text/notes, snapshot versions, date gates and tombstones")
    func structuredChecklist() throws {
        let fixture = try Fixture(persistentFixture: true)
        defer { fixture.clean() }
        let url = fixture.root.appending(path: "anchor.store")
        let legacy = DailyChecklistStore(storeURL: url)
        let store = DailyChecklistStore(storeURL: url, container: fixture.container)
        let day = DailyChecklist.dateKey(for: .now)
        let parts = day.split(separator: "-").compactMap { Int($0) }
        let isoDay = String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2])
        let old = try legacy.add("Existing checkbox")
        let oldID = try #require(old.items.first?.id)
        _ = try legacy.setNote("PRIVATE-CHECKLIST-NOTE", itemID: oldID, on: day)
        let withText = try legacy.add("PRIVATE-TEXT-TITLE", kind: .text)
        let textID = try #require(withText.items.last?.id)
        _ = try legacy.setText("PRIVATE-TEXT-VALUE", itemID: textID, on: day)
        let context = fixture.container.mainContext
        let before = try context.fetchCount(FetchDescriptor<AnchorContinuityRecord>())
        func snapshot(_ offset: Int? = nil) throws -> [String: Any] {
            var arguments: [String: Any] = ["day": isoDay]
            if let offset { arguments["offset"] = offset; arguments["limit"] = 1 }
            let outcome = call(fixture, try json(arguments), tool: "anchor_get_checklist")
            guard case .read(let raw) = outcome else { throw AnchorCommandError.save }
            #expect(!raw.contains("PRIVATE-"))
            return try object(raw)
        }
        func version() throws -> String { try #require(try snapshot()["version"] as? String) }
        let first = try snapshot()
        #expect((first["items"] as? [[String: Any]])?.count == 1)
        #expect(try context.fetchCount(FetchDescriptor<AnchorContinuityRecord>()) == before)
        let initialVersion = try #require(first["version"] as? String)
        let numberID = UUID()
        let add = try command(.addChecklistItem, args: ["dayKey": isoDay, "itemID": numberID.uuidString,
            "title": "Typed number", "checklistKind": "number", "expectedVersion": initialVersion])
        _ = try applied(call(fixture, add))
        #expect(call(fixture, add) == .indeterminate("execution_unconfirmed"))
        let stale = call(fixture, try command(.setChecklistChecked, args: ["dayKey": isoDay, "itemID": oldID.uuidString,
            "checked": true, "expectedVersion": initialVersion]))
        guard case .rejected(let staleCode, _) = stale else { throw AnchorCommandError.save }
        #expect(staleCode == "record_changed")
        let current = try version()
        #expect(try snapshot(0)["version"] as? String == current)
        _ = try applied(call(fixture, try command(.setChecklistNumber, args: ["dayKey": isoDay, "itemID": numberID.uuidString,
            "number": 0, "expectedVersion": current])))
        #expect(try store.load().items.first(where: { $0.id == numberID })?.number(on: day) == 0)
        _ = try applied(call(fixture, try command(.setChecklistNumber, args: ["dayKey": isoDay, "itemID": numberID.uuidString,
            "number": NSNull(), "expectedVersion": version()])))
        #expect(try store.load().items.first(where: { $0.id == numberID })?.number(on: day) == nil)
        #expect(call(fixture, try command(.setChecklistNumber, args: ["dayKey": isoDay, "itemID": numberID.uuidString,
            "expectedVersion": version()])) == .rejected("invalid_arguments"))
        _ = try applied(call(fixture, try command(.setChecklistChecked, args: ["dayKey": isoDay, "itemID": oldID.uuidString,
            "checked": true, "expectedVersion": version()])))
        _ = try applied(call(fixture, try command(.renameChecklistItem, args: ["dayKey": isoDay, "itemID": oldID.uuidString,
            "title": "Renamed checkbox", "expectedVersion": version()])))
        _ = try applied(call(fixture, try command(.removeChecklistItem, args: ["dayKey": isoDay, "itemID": oldID.uuidString,
            "expectedVersion": version()])))
        let final = try store.load()
        #expect(final.items.first(where: { $0.id == textID })?.text(on: day) == "PRIVATE-TEXT-VALUE")
        let history = final.history(in: DateInterval(start: .now, end: .now.addingTimeInterval(1)))
        #expect(history.days.flatMap(\.items).contains { $0.id == oldID && $0.text == "PRIVATE-CHECKLIST-NOTE" })
        let projected = try snapshot()
        #expect((projected["items"] as? [[String: Any]])?.contains { $0["id"] as? String == oldID.uuidString && $0["isArchived"] as? Bool == true } == true)
        let tombstoneReuse = call(fixture, try command(.addChecklistItem, args: ["dayKey": isoDay, "itemID": oldID.uuidString,
            "title": "Reuse", "checklistKind": "checkbox", "expectedVersion": version()]))
        guard case .rejected(let reuseCode, _) = tombstoneReuse else { throw AnchorCommandError.save }
        #expect(reuseCode == "record_changed")
        let textEdit = call(fixture, try command(.renameChecklistItem, args: ["dayKey": isoDay, "itemID": textID.uuidString,
            "title": "No", "expectedVersion": version()]))
        guard case .rejected(let textCode, _) = textEdit else { throw AnchorCommandError.save }
        #expect(textCode == "protected_record")
        let pastSnapshot = try read(call(fixture, try json(["day": "2020-01-01"]), tool: "anchor_get_checklist"))
        let pastVersion = try #require(pastSnapshot["version"] as? String)
        let past = call(fixture, try command(.setChecklistNumber, args: ["dayKey": "2020-01-01", "itemID": numberID.uuidString,
            "number": 3, "expectedVersion": pastVersion]))
        guard case .rejected(let pastCode, _) = past else { throw AnchorCommandError.save }
        #expect(pastCode == "protected_record")
    }

    @Test("Actual entry and timetable log operations preserve independent private reflections and reject stale writes")
    func actualTimeParity() throws {
        let fixture = try Fixture(persistentFixture: true)
        defer { fixture.clean() }
        let context = fixture.container.mainContext
        let store = DayLedgerStore(storeURL: fixture.root.appending(path: "anchor.store"), container: fixture.container)
        let now = Date()
        let start = now.addingTimeInterval(-1_800)
        let end = now.addingTimeInterval(-900)
        func exact(_ kind: String, _ id: UUID) throws -> [String: Any] {
            let outcome = call(fixture, try json(["kind": kind, "id": id.uuidString]), tool: "anchor_get_native_records")
            guard case .read(let raw) = outcome else { throw AnchorCommandError.save }
            #expect(!raw.contains("PRIVATE-"))
            return try #require((try object(raw)["records"] as? [[String: Any]])?.first)
        }
        func version(_ kind: String, _ id: UUID) throws -> String { try #require(try exact(kind, id)["version"] as? String) }
        let entryID = UUID()
        _ = try applied(call(fixture, try command(.createActualEntry, args: ["entryID": entryID.uuidString, "title": "Actual fixture",
            "startedAt": timestamp(start), "endedAt": timestamp(end)])))
        let entryVersion = try version("actualEntry", entryID)
        _ = try applied(call(fixture, try command(.updateActualEntry, args: ["entryID": entryID.uuidString, "title": "Updated actual",
            "startedAt": timestamp(start), "endedAt": timestamp(now), "expectedVersion": entryVersion])))
        let stale = call(fixture, try command(.deleteActualEntry, args: ["entryID": entryID.uuidString, "expectedVersion": entryVersion]))
        guard case .rejected(let staleCode, _) = stale else { throw AnchorCommandError.save }
        #expect(staleCode == "record_changed")
        _ = try applied(call(fixture, try command(.deleteActualEntry, args: ["entryID": entryID.uuidString,
            "expectedVersion": version("actualEntry", entryID)])))
        #expect(call(fixture, try json(["kind": "actualEntry", "id": entryID.uuidString]), tool: "anchor_get_native_records") == .rejected("reference_missing"))
        let privateEntry = DayLedgerEntry(title: "Private reflection fixture", start: start, end: end, notes: "PRIVATE-REFLECTION")
        try store.save(privateEntry, replacing: nil)
        _ = try applied(call(fixture, try command(.updateActualEntry, args: ["entryID": privateEntry.id.uuidString, "title": "Edit without note",
            "startedAt": timestamp(start), "endedAt": timestamp(now), "expectedVersion": version("actualEntry", privateEntry.id)])))
        #expect(try store.load().entries.first(where: { $0.id == privateEntry.id })?.notes == "PRIVATE-REFLECTION")
        let protected = call(fixture, try command(.deleteActualEntry, args: ["entryID": privateEntry.id.uuidString,
            "expectedVersion": version("actualEntry", privateEntry.id)]))
        guard case .rejected(let protectedCode, _) = protected else { throw AnchorCommandError.save }
        #expect(protectedCode == "protected_record")
        let blockID = UUID()
        _ = try applied(call(fixture, try command(.createTimeLog, args: ["blockID": blockID.uuidString, "title": "Ongoing fixture",
            "startedAt": timestamp(start), "endedAt": NSNull(), "kind": "focus"])))
        let block = try #require(try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == blockID })).first)
        #expect(block.isUnplannedTimeLog && block.state == .inProgress && block.actualEndedAt == nil)
        let current = try #require((try exact("planBlock", blockID)["data"] as? [String: Any])?["updatedAt"] as? String)
        let copy = DayLedgerEntry(id: blockID, title: "Review copy", start: start, end: end, notes: "PRIVATE-REVIEW", sourcePlanID: blockID)
        try store.save(copy, replacing: nil)
        _ = try applied(call(fixture, try command(.updateTimeLog, args: ["blockID": blockID.uuidString, "title": "Finished fixture",
            "startedAt": timestamp(start), "endedAt": timestamp(end), "kind": "focus", "expectedUpdatedAt": current])))
        let persisted = try #require(try ModelContext(fixture.container).fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == blockID })).first)
        #expect(persisted.state == .completed && persisted.actualEndedAt != nil)
        let copyAfter = try #require(try store.load().entries.first(where: { $0.id == blockID }))
        #expect(copyAfter.title == "Finished fixture" && copyAfter.notes == "PRIVATE-REVIEW")
        let final = try #require((try exact("planBlock", blockID)["data"] as? [String: Any])?["updatedAt"] as? String)
        _ = try applied(call(fixture, try command(.deleteTimeLog, args: ["blockID": blockID.uuidString, "expectedUpdatedAt": final])))
        #expect(try store.load().entries.first(where: { $0.id == blockID })?.notes == "PRIVATE-REVIEW")
        #expect(call(fixture, try json(["kind": "planBlock", "id": blockID.uuidString]), tool: "anchor_get_native_records") == .rejected("reference_missing"))
        let invalid = call(fixture, try command(.createTimeLog, args: ["blockID": UUID().uuidString, "title": "Future log",
            "startedAt": timestamp(now.addingTimeInterval(3600)), "endedAt": NSNull(), "kind": "focus"]))
        guard case .rejected(let invalidCode, _) = invalid else { throw AnchorCommandError.save }
        #expect(invalidCode == "invalid_arguments")
    }

    @Test("Habit and day confirmation commands use exact structured native day preconditions")
    func habitAndConfirmation() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let context = fixture.container.mainContext
        let habit = ScheduleTemplate(title: "Fixture habit", details: "PRIVATE-HABIT-NOTE", startMinutesFromMidnight: 540,
            plannedSeconds: 600, isBehaviorHabit: true)
        let ordinary = ScheduleTemplate(title: "Ordinary", startMinutesFromMidnight: 600, plannedSeconds: 1200)
        context.insert(habit); context.insert(ordinary); try context.save()
        let zone = TimeZone.current.identifier
        let day = DailyChecklist.dateKey(for: .now)
        let parts = day.split(separator: "-").compactMap { Int($0) }
        let isoDay = String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2])
        func snapshot(habitID: UUID? = nil) throws -> [String: Any] {
            var args: [String: Any] = ["day": isoDay, "timeZone": zone]
            if let habitID { args["habitID"] = habitID.uuidString }
            let result = call(fixture, try json(args), tool: "anchor_get_planner_day")
            guard case .read(let raw) = result else { throw AnchorCommandError.save }
            #expect(!raw.contains("PRIVATE-"))
            return try object(raw)
        }
        func version(habitID: UUID? = nil) throws -> String { try #require(try snapshot(habitID: habitID)["version"] as? String) }
        let first = try version(habitID: habit.id)
        _ = try applied(call(fixture, try command(.setHabitCompleted, args: ["habitID": habit.id.uuidString, "dayKey": isoDay,
            "timeZone": zone, "checked": true, "expectedVersion": first])))
        let completed = try #require((try snapshot(habitID: habit.id)["completion"] as? [String: Any])?["data"] as? [String: Any])
        #expect(completed["isCompleted"] as? Bool == true)
        let stale = call(fixture, try command(.setHabitCompleted, args: ["habitID": habit.id.uuidString, "dayKey": isoDay,
            "timeZone": zone, "checked": false, "expectedVersion": first]))
        guard case .rejected(let staleCode, _) = stale else { throw AnchorCommandError.save }
        #expect(staleCode == "record_changed")
        let blockID = UUID()
        _ = try applied(call(fixture, try command(.placeHabit, args: ["habitID": habit.id.uuidString, "blockID": blockID.uuidString,
            "dayKey": isoDay, "timeZone": zone, "plannedStart": timestamp(.now), "plannedSeconds": 600,
            "expectedVersion": version(habitID: habit.id)])))
        #expect((try snapshot(habitID: habit.id)["placedBlock"] as? [String: Any])?["id"] as? String == blockID.uuidString)
        let baseline = try version()
        ordinary.updatedAt = .now.addingTimeInterval(1)
        try context.save()
        let drift = call(fixture, try command(.recordDayConfirmation, args: ["dayKey": isoDay, "timeZone": zone, "decision": "usual", "expectedVersion": baseline]))
        guard case .rejected(let driftCode, _) = drift else { throw AnchorCommandError.save }
        #expect(driftCode == "record_changed")
        _ = try applied(call(fixture, try command(.recordDayConfirmation, args: ["dayKey": isoDay, "timeZone": zone,
            "decision": "adjusted", "expectedVersion": version()])))
        let confirmation = try #require((try snapshot()["confirmation"] as? [String: Any])?["data"] as? [String: Any])
        #expect(confirmation["decisionRaw"] as? String == "adjusted")
        #expect(try snapshot().keys.contains("baseline") == false)
    }

    @Test("Planner check-ins expose outcomes and preserve private blocker explanations")
    func plannerCheckIn() throws {
        let fixture = try Fixture(persistentFixture: true)
        defer { fixture.clean() }
        let context = fixture.container.mainContext
        let block = PlanBlock(title: "Check in fixture", plannedStart: .now, plannedSeconds: 600)
        let blocked = PlanBlock(title: "Blocked fixture", plannedStart: .now, plannedSeconds: 600)
        context.insert(block); context.insert(blocked); try context.save()
        let store = PlannerCheckInStore(storeURL: fixture.root.appending(path: "anchor.store"), container: fixture.container)
        let blockedRecord = PlannerCheckIn(id: blocked.id, title: blocked.title, plannedStart: blocked.plannedStart, outcome: .blocked, reason: "PRIVATE-BLOCKER")
        try store.save(blockedRecord)
        func readCheckIn(_ id: UUID) throws -> [String: Any] {
            let outcome = call(fixture, try json(["kind": "plannerCheckIn", "id": id.uuidString]), tool: "anchor_get_native_records")
            guard case .read(let raw) = outcome else { throw AnchorCommandError.save }
            #expect(!raw.contains("PRIVATE-"))
            return try #require((try object(raw)["records"] as? [[String: Any]])?.first)
        }
        _ = try applied(call(fixture, try command(.savePlannerCheckIn, args: ["blockID": block.id.uuidString, "outcome": "Successful",
            "expectedUpdatedAt": timestamp(block.updatedAt), "expectedVersion": NSNull()])))
        let originalVersion = try #require(try readCheckIn(block.id)["version"] as? String)
        _ = try applied(call(fixture, try command(.savePlannerCheckIn, args: ["blockID": block.id.uuidString, "outcome": "Unsuccessful",
            "expectedUpdatedAt": timestamp(block.updatedAt), "expectedVersion": originalVersion])))
        #expect(try store.load().records[block.id]?.outcome == .unsuccessful)
        let protected = call(fixture, try command(.savePlannerCheckIn, args: ["blockID": blocked.id.uuidString, "outcome": "Successful",
            "expectedUpdatedAt": timestamp(blocked.updatedAt), "expectedVersion": try #require(try readCheckIn(blocked.id)["version"] as? String)]))
        guard case .rejected(let protectedCode, _) = protected else { throw AnchorCommandError.save }
        #expect(protectedCode == "protected_record")
        #expect(try store.load().records[blocked.id]?.reason == "PRIVATE-BLOCKER")
        #expect(call(fixture, try command(.savePlannerCheckIn, args: ["blockID": block.id.uuidString, "outcome": "Blocked",
            "expectedUpdatedAt": timestamp(block.updatedAt), "expectedVersion": NSNull()])) == .rejected("invalid_arguments"))
    }

    @Test("Safe native analytics uses the same aggregate math and never projects private notes or learned keywords")
    func nativeAnalytics() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let context = fixture.container.mainContext
        let tag = SavedTag(name: "Fixture tag")
        let project = Project(name: "Fixture work", notes: "PRIVATE-PROJECT")
        let goal = Goal(title: "Fixture goal", notes: "PRIVATE-GOAL")
        let start = Date().addingTimeInterval(-1200)
        let session = FocusSession(goal: goal, intent: "Fixture", project: project, notes: "PRIVATE-SESSION",
            tagIDStrings: [tag.id.uuidString, "PRIVATE-LEGACY-TAG"], plannedSeconds: 600, startedAt: start)
        session.state = .finished
        session.runningSince = nil
        session.bankedSeconds = 600
        session.endedAt = start.addingTimeInterval(600)
        session.endReason = .completed
        let distraction = Distraction(note: "PRIVATE-DISTRACTION", capturedAt: start.addingTimeInterval(100), session: session)
        distraction.privateKeywords = ["PRIVATE-LEARNED-KEYWORD"]
        distraction.kind = .notification
        let machine = MachineActivityDay(day: start, activeSeconds: 20, trackedSeconds: 10)
        context.insert(tag); context.insert(project); context.insert(goal); context.insert(session); context.insert(distraction); context.insert(machine)
        try distraction.persistPrivateContent(in: context)
        try context.save()
        let from = timestamp(start.addingTimeInterval(-60)), to = timestamp(Date().addingTimeInterval(60))
        func query(_ metric: String, limit: Int? = nil, offset: Int? = nil) throws -> [String: Any] {
            var args: [String: Any] = ["from": from, "to": to, "timeZone": "UTC", "metric": metric]
            args["limit"] = limit; args["offset"] = offset
            let result = call(fixture, try json(args), tool: "anchor_get_native_analytics")
            guard case .read(let raw) = result else { throw AnchorCommandError.save }
            #expect(!raw.contains("PRIVATE-"))
            return try object(raw)
        }
        let overview = try #require((try query("overview")["rows"] as? [[String: Any]])?.first)
        #expect(overview["focusedSeconds"] as? Double == 600)
        #expect(overview["sessionCount"] as? Int == 1 && overview["completedCount"] as? Int == 1)
        #expect(overview["distractionCount"] as? Int == 1 && overview["completionRate"] as? Double == 1)
        for metric in ["project", "tag", "goal", "distraction", "hour", "weekday", "day", "distractionTiming", "machinePresence"] {
            #expect(try (query(metric)["rows"] as? [[String: Any]])?.isEmpty == false)
        }
        let tagRow = try #require((try query("tag")["rows"] as? [[String: Any]])?.first)
        #expect(tagRow["label"] as? String == "Fixture tag")
        let hours = try query("hour", limit: 5)
        #expect((hours["rows"] as? [[String: Any]])?.count == 5 && hours["nextOffset"] as? Int == 5)
        let next = try query("hour", limit: 5, offset: 5)
        #expect((next["rows"] as? [[String: Any]])?.first?["hour"] as? Int == 5)
        #expect(call(fixture, try json(["from": from,"to": to,"timeZone": "UTC","metric": "recurringKeywords"]), tool: "anchor_get_native_analytics") == .rejected("invalid_arguments"))
    }

}
#endif
