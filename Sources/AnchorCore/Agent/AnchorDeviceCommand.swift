#if !os(watchOS)
import Foundation
import SwiftData

struct AnchorDeviceCommand: Equatable {
    enum Action: String, CaseIterable, Codable, Sendable {
        case start = "start_focus"
        case pause = "pause_focus"
        case resume = "resume_focus"
        case extend = "extend_focus"
        case end = "end_focus"
        case capture = "capture_distraction"
        case dismissCapture = "dismiss_capture"
        case copyDay = "copy_day"
        case materializeDay = "materialize_day"
        case reconcileTemplate = "reconcile_template"
        case createBlock = "create_block"
        case updateBlock = "update_block"
        case deleteBlock = "delete_block"
        case createTemplate = "create_template"
        case updateTemplate = "update_template"
        case archiveTemplate = "archive_template"
        case setThreeThingTitle = "set_three_thing_title"
        case setThreeThingDone = "set_three_thing_done"
        case updateSessionMetadata = "update_session_metadata"
        case updateDistractionMetadata = "update_distraction_metadata"
        case addChecklistItem = "add_checklist_item"
        case renameChecklistItem = "rename_checklist_item"
        case removeChecklistItem = "remove_checklist_item"
        case setChecklistChecked = "set_checklist_checked"
        case setChecklistNumber = "set_checklist_number"
        case createActualEntry = "create_actual_entry"
        case updateActualEntry = "update_actual_entry"
        case deleteActualEntry = "delete_actual_entry"
        case createTimeLog = "create_time_log"
        case updateTimeLog = "update_time_log"
        case deleteTimeLog = "delete_time_log"
        case setHabitCompleted = "set_habit_completed"
        case placeHabit = "place_habit"
        case recordDayConfirmation = "record_day_confirmation"
        case savePlannerCheckIn = "save_planner_check_in"

        var isPlanner: Bool {
            switch self {
            case .start, .pause, .resume, .extend, .end, .capture, .dismissCapture: false
            default: true
            }
        }

        var plannerNotification: Notification.Name? {
            switch self {
            case .setThreeThingTitle, .setThreeThingDone: .threeThingsChanged
            case .addChecklistItem, .renameChecklistItem, .removeChecklistItem, .setChecklistChecked, .setChecklistNumber: .dailyChecklistChanged
            case .createActualEntry, .updateActualEntry, .deleteActualEntry, .createTimeLog, .updateTimeLog, .deleteTimeLog: .actualEntriesChanged
            case .savePlannerCheckIn: .plannerCheckInsChanged
            default: nil
            }
        }

        var allowedKeys: Set<String> {
            let block: Set<String> = ["blockID", "title", "plannedStart", "plannedSeconds", "kind", "flexibility", "projectID"]
            let template: Set<String> = ["templateID", "title", "startMinutesFromMidnight", "plannedSeconds", "weekdayMask", "kind", "flexibility", "projectID", "timeZone"]
            switch self {
            case .start: return ["intent", "minutes", "goalID", "projectID", "planBlockID", "tagIDStrings"]
            case .pause, .resume, .capture, .dismissCapture: return []
            case .extend: return ["minutes"]
            case .end: return ["reason"]
            case .copyDay: return ["sourceDay", "targetDay", "timeZone", "entryIDs"]
            case .materializeDay: return ["day", "timeZone"]
            case .reconcileTemplate: return ["templateID", "expectedUpdatedAt", "from", "timeZone"]
            case .createBlock: return block
            case .updateBlock: return block.union(["expectedUpdatedAt"])
            case .deleteBlock: return ["blockID", "expectedUpdatedAt"]
            case .createTemplate: return template.union(["day"])
            case .updateTemplate: return template.union(["expectedUpdatedAt"])
            case .archiveTemplate: return ["templateID", "expectedUpdatedAt", "timeZone"]
            case .setThreeThingTitle: return ["dayKey", "slot", "title", "expectedVersion"]
            case .setThreeThingDone: return ["dayKey", "slot", "checked", "expectedVersion"]
            case .updateSessionMetadata: return ["sessionID", "intent", "projectID", "tagIDStrings", "expectedVersion"]
            case .updateDistractionMetadata: return ["distractionID", "tagIDStrings", "distractionKind", "handled", "expectedVersion"]
            case .addChecklistItem: return ["itemID", "dayKey", "title", "checklistKind", "expectedVersion"]
            case .renameChecklistItem: return ["itemID", "dayKey", "title", "expectedVersion"]
            case .removeChecklistItem: return ["itemID", "dayKey", "expectedVersion"]
            case .setChecklistChecked: return ["itemID", "dayKey", "checked", "expectedVersion"]
            case .setChecklistNumber: return ["itemID", "dayKey", "number", "expectedVersion"]
            case .createActualEntry: return ["entryID", "title", "startedAt", "endedAt"]
            case .updateActualEntry: return ["entryID", "title", "startedAt", "endedAt", "expectedVersion"]
            case .deleteActualEntry: return ["entryID", "expectedVersion"]
            case .createTimeLog: return ["blockID", "title", "startedAt", "endedAt", "kind", "projectID"]
            case .updateTimeLog: return ["blockID", "title", "startedAt", "endedAt", "kind", "projectID", "expectedUpdatedAt"]
            case .deleteTimeLog: return ["blockID", "expectedUpdatedAt"]
            case .setHabitCompleted: return ["habitID", "dayKey", "timeZone", "checked", "expectedVersion"]
            case .placeHabit: return ["habitID", "blockID", "dayKey", "timeZone", "plannedStart", "plannedSeconds", "expectedVersion"]
            case .recordDayConfirmation: return ["dayKey", "timeZone", "decision", "expectedVersion"]
            case .savePlannerCheckIn: return ["blockID", "outcome", "expectedUpdatedAt", "expectedVersion"]
            }
        }
    }

    struct Arguments: Decodable, Equatable {
        var intent: String?
        var minutes: Int?
        var goalID: UUID?
        var projectID: UUID?
        var planBlockID: UUID?
        var tagIDStrings: [String]?
        var reason: SessionEndReason?
        var sourceDay: Date?
        var targetDay: Date?
        var day: Date?
        var timeZone: String?
        var entryIDs: [UUID]?
        var templateID: UUID?
        var from: Date?
        var blockID: UUID?
        var expectedUpdatedAt: Date?
        var title: String?
        var plannedStart: Date?
        var plannedSeconds: Int?
        var kind: PlanBlockKind?
        var flexibility: ScheduleFlexibility?
        var startMinutesFromMidnight: Int?
        var weekdayMask: Int?
        var dayKey: String?
        var slot: Int?
        var checked: Bool?
        var expectedVersion: String?
        var sessionID: UUID?
        var distractionID: UUID?
        var distractionKind: DistractionKind?
        var handled: Bool?
        var itemID: UUID?
        var checklistKind: DailyChecklist.Item.Kind?
        var number: Double?
        var entryID: UUID?
        var startedAt: Date?
        var endedAt: Date?
        var habitID: UUID?
        var decision: DayPlanConfirmationDecision?
        var outcome: PlannerOutcome?

        static func decode(_ json: String, action: Action) throws -> Self {
            guard json.utf8.count <= 12_000,
                  let data = json.data(using: .utf8),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys).isSubset(of: action.allowedKeys) else { throw AnchorCommandError.invalidArguments }
            if action == .setChecklistNumber, !object.keys.contains("number") { throw AnchorCommandError.invalidArguments }
            if action == .savePlannerCheckIn, !object.keys.contains("expectedVersion") { throw AnchorCommandError.invalidArguments }
            if action == .createTimeLog || action == .updateTimeLog {
                guard object.keys.contains("endedAt") else { throw AnchorCommandError.invalidArguments }
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let container = try decoder.singleValueContainer()
                let value = try container.decode(String.self)
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                guard let date = fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value) else {
                    throw AnchorCommandError.invalidArguments
                }
                return date
            }
            let arguments = try decoder.decode(Self.self, from: data)
            try arguments.validate(action)
            return arguments
        }

        func validate(_ action: Action) throws {
            func validText(_ text: String?) -> Bool {
                guard let text else { return false }
                return text.count <= 240 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            func validDuration() -> Bool {
                plannedSeconds.map { (60...86_400).contains($0) } ?? false
            }
            func validSchedule() -> Bool {
                validText(title) && validDuration() && kind != nil && flexibility != nil
            }
            func validZone() -> Bool {
                timeZone.flatMap(TimeZone.init(identifier:)) != nil
            }
            func validVersion() -> Bool {
                guard let expectedVersion else { return false }
                return expectedVersion.utf8.count == 64 && expectedVersion.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            func validTags() -> Bool {
                guard let tagIDStrings else { return false }
                return tagIDStrings.count <= 50 && Set(tagIDStrings.compactMap(UUID.init(uuidString:))).count == tagIDStrings.count
            }
            switch action {
            case .start:
                guard validText(intent), let minutes, (0...1440).contains(minutes),
                      (tagIDStrings?.count ?? 0) <= 50,
                      (tagIDStrings ?? []).allSatisfy({ UUID(uuidString: $0) != nil }) else { throw AnchorCommandError.invalidArguments }
            case .extend:
                guard let minutes, (1...1440).contains(minutes) else { throw AnchorCommandError.invalidArguments }
            case .copyDay:
                guard sourceDay != nil, targetDay != nil, validZone(), (entryIDs?.count ?? 0) <= 500 else { throw AnchorCommandError.invalidArguments }
            case .materializeDay:
                guard day != nil, validZone() else { throw AnchorCommandError.invalidArguments }
            case .reconcileTemplate:
                guard templateID != nil, expectedUpdatedAt != nil, from != nil, validZone() else { throw AnchorCommandError.invalidArguments }
            case .createBlock, .updateBlock:
                guard blockID != nil, validSchedule(), plannedStart != nil,
                      action == .createBlock || expectedUpdatedAt != nil else { throw AnchorCommandError.invalidArguments }
            case .deleteBlock:
                guard blockID != nil, expectedUpdatedAt != nil else { throw AnchorCommandError.invalidArguments }
            case .createTemplate, .updateTemplate:
                guard templateID != nil, validSchedule(), validZone(),
                      let startMinutesFromMidnight, (0...1439).contains(startMinutesFromMidnight),
                      let weekdayMask, (0...127).contains(weekdayMask),
                      action == .createTemplate ? day != nil : expectedUpdatedAt != nil else { throw AnchorCommandError.invalidArguments }
            case .archiveTemplate:
                guard templateID != nil, expectedUpdatedAt != nil, validZone() else { throw AnchorCommandError.invalidArguments }
            case .end:
                guard reason == nil || reason == .endedEarly else { throw AnchorCommandError.invalidArguments }
            case .setThreeThingTitle, .setThreeThingDone:
                guard validVersion(), let dayKey, AnchorNativeRecords.nativeDayKey(dayKey) != nil,
                      let slot, ThreeThingsDay.slots.contains(slot),
                      action == .setThreeThingTitle ? (title.map { $0.count <= 240 } ?? false) : checked != nil else {
                    throw AnchorCommandError.invalidArguments
                }
            case .updateSessionMetadata:
                guard validVersion(), sessionID != nil, intent.map({ $0.count <= 240 }) == true, validTags() else { throw AnchorCommandError.invalidArguments }
            case .updateDistractionMetadata:
                guard validVersion(), distractionID != nil, validTags(), handled != nil else { throw AnchorCommandError.invalidArguments }
            case .addChecklistItem, .renameChecklistItem, .removeChecklistItem, .setChecklistChecked, .setChecklistNumber:
                guard validVersion(), itemID != nil, let dayKey, AnchorNativeRecords.nativeDayKey(dayKey) != nil else {
                    throw AnchorCommandError.invalidArguments
                }
                switch action {
                case .addChecklistItem:
                    guard validText(title), checklistKind == .checkbox || checklistKind == .number else { throw AnchorCommandError.invalidArguments }
                case .renameChecklistItem:
                    guard validText(title) else { throw AnchorCommandError.invalidArguments }
                case .setChecklistChecked:
                    guard checked != nil else { throw AnchorCommandError.invalidArguments }
                case .setChecklistNumber:
                    guard number?.isFinite != false else { throw AnchorCommandError.invalidArguments }
                default: break
                }
            case .createActualEntry, .updateActualEntry:
                guard entryID != nil, validText(title), let startedAt, let endedAt, endedAt > startedAt,
                      action == .createActualEntry || validVersion() else { throw AnchorCommandError.invalidArguments }
            case .deleteActualEntry:
                guard entryID != nil, validVersion() else { throw AnchorCommandError.invalidArguments }
            case .createTimeLog, .updateTimeLog:
                guard blockID != nil, validText(title), let startedAt,
                      endedAt.map({ $0 > startedAt }) != false, kind != nil,
                      action == .createTimeLog || expectedUpdatedAt != nil else { throw AnchorCommandError.invalidArguments }
            case .deleteTimeLog:
                guard blockID != nil, expectedUpdatedAt != nil else { throw AnchorCommandError.invalidArguments }
            case .setHabitCompleted, .placeHabit, .recordDayConfirmation:
                guard validVersion(), let dayKey, AnchorNativeRecords.nativeDayKey(dayKey) != nil, validZone() else {
                    throw AnchorCommandError.invalidArguments
                }
                switch action {
                case .setHabitCompleted:
                    guard habitID != nil, checked != nil else { throw AnchorCommandError.invalidArguments }
                case .placeHabit:
                    guard habitID != nil, blockID != nil, plannedStart != nil, validDuration() else { throw AnchorCommandError.invalidArguments }
                case .recordDayConfirmation:
                    guard decision != nil else { throw AnchorCommandError.invalidArguments }
                default: break
                }
            case .savePlannerCheckIn:
                guard blockID != nil, expectedUpdatedAt != nil, outcome == .successful || outcome == .unsuccessful,
                      expectedVersion == nil || validVersion() else { throw AnchorCommandError.invalidArguments }
            case .pause, .resume, .capture, .dismissCapture: break
            }
        }
    }

    let id: UUID
    let targetDeviceID: UUID
    let consentGeneration: UUID
    let action: Action
    let issuedAt: Date
    let expiresAt: Date
    let expectedSessionID: UUID?
    let args: Arguments

    func validate(deviceID: UUID, generation: UUID, now: Date) throws {
        guard targetDeviceID == deviceID, consentGeneration == generation else { throw AnchorCommandError.consent }
        guard expiresAt > now, issuedAt <= now.addingTimeInterval(30), expiresAt > issuedAt,
              expiresAt.timeIntervalSince(issuedAt) <= 300 else { throw AnchorCommandError.expired }
        guard (action.isPlanner || action == .start) == (expectedSessionID == nil) else { throw AnchorCommandError.sessionState }
        try args.validate(action)
    }
}

enum AnchorCommandError: String, Error, Codable {
    case invalidArguments = "invalid_arguments"
    case consent = "consent_changed"
    case expired
    case sessionState = "session_state_changed"
    case unsaved = "unsaved_local_edits"
    case reference = "reference_missing"
    case stale = "record_changed"
    case protected = "protected_record"
    case save = "save_failed"
    case interrupted = "execution_unconfirmed"
}

struct AnchorDeviceReceipt: Codable, Equatable {
    enum Status: String, Codable { case applied, failed, unconfirmed }
    struct Result: Codable, Equatable {
        var affectedRecordIDs: [UUID]
        var affectedRecordCount: Int
    }
    let commandID: UUID
    let targetDeviceID: UUID
    let consentGeneration: UUID
    let action: AnchorDeviceCommand.Action
    var status: Status
    var completedAt: Date
    var sessionID: UUID?
    var sessionState: String
    var capturePresented: Bool
    var result: Result?
    var errorCode: AnchorCommandError?

    @MainActor init(command: AnchorDeviceCommand, controller: FocusController) {
        commandID = command.id
        targetDeviceID = command.targetDeviceID
        consentGeneration = command.consentGeneration
        action = command.action
        status = .unconfirmed
        completedAt = .now
        sessionID = controller.session?.id
        sessionState = controller.session?.state.rawValue ?? "idle"
        capturePresented = controller.isCapturing
        errorCode = .interrupted
    }
}

@MainActor
struct AnchorDeviceCommandExecutor {
    let controller: FocusController
    let context: ModelContext
    var linkedReminderMutation: LinkedReminderMutationHandler? = nil

    func execute(_ command: AnchorDeviceCommand, deviceID: UUID, generation: UUID, now: Date = .now) -> AnchorDeviceReceipt {
        var receipt = AnchorDeviceReceipt(command: command, controller: controller)
        do {
            try command.validate(deviceID: deviceID, generation: generation, now: now)
            try ensureSavedContext()
            controller.synchronizeActiveSessionFromStore()
            try ensureSavedContext()
            let running = SessionState.running.rawValue
            let paused = SessionState.paused.rawValue
            let active = try context.fetch(FetchDescriptor<FocusSession>(predicate: #Predicate {
                $0.stateRaw == running || $0.stateRaw == paused
            }))
            guard active.count <= 1, active.first?.id == controller.session?.id else { throw AnchorCommandError.sessionState }
            if command.action.isPlanner {
                guard controller.session == nil else { throw AnchorCommandError.sessionState }
                do {
                    let ids = try executePlanner(command, now: now)
                    receipt.result = .init(affectedRecordIDs: Array(ids.prefix(500)), affectedRecordCount: ids.count)
                    if !ids.isEmpty, let notification = command.action.plannerNotification {
                        NotificationCenter.default.post(name: notification, object: nil)
                    }
                } catch {
                    if context.hasChanges { context.rollback() }
                    throw error
                }
            } else {
                try executeFocus(command)
            }
            receipt.status = .applied
            receipt.errorCode = nil
        } catch {
            receipt.status = .failed
            receipt.errorCode = (error as? AnchorCommandError) ?? .save
        }
        receipt.completedAt = .now
        receipt.sessionID = controller.session?.id ?? (receipt.status == .applied && command.action == .end ? command.expectedSessionID : nil)
        receipt.sessionState = controller.session?.state.rawValue ?? (receipt.status == .applied && command.action == .end ? "finished" : "idle")
        receipt.capturePresented = controller.isCapturing
        return receipt
    }

    /// The Mac's passive presence monitor banks aggregate activity between
    /// saves. Flush only those automatic observations while protecting every
    /// unsaved user edit, including a pending deletion.
    private func ensureSavedContext() throws {
        guard context.hasChanges else { return }
        guard Self.hasOnlyAutomaticPresenceChanges(in: context) else { throw AnchorCommandError.unsaved }
        do { try context.save() } catch { throw AnchorCommandError.unsaved }
    }

    static func hasOnlyAutomaticPresenceChanges(in context: ModelContext) -> Bool {
        let changed = context.changedModelsArray + context.insertedModelsArray
        return !changed.isEmpty && changed.allSatisfy { $0 is MachineActivityDay } && context.deletedModelsArray.isEmpty
    }

    private func executeFocus(_ command: AnchorDeviceCommand) throws {
        let args = command.args
        if command.action == .start {
            guard controller.session == nil, !controller.isCapturing else { throw AnchorCommandError.sessionState }
            let goal = try args.goalID.map { id in
                guard let goal = try context.fetch(FetchDescriptor<Goal>()).first(where: { $0.id == id && !$0.isArchived }) else { throw AnchorCommandError.reference }
                return goal
            }
            let block = try args.planBlockID.map { id in
                guard let block = try context.fetch(FetchDescriptor<PlanBlock>()).first(where: { $0.id == id }),
                      block.stateRaw == PlanBlockState.planned.rawValue, block.sessionID == nil, block.actualStartedAt == nil,
                      block.actualEndedAt == nil, block.plannedEnd > .now, !block.isUnplannedTimeLog else { throw AnchorCommandError.reference }
                return block
            }
            let project = try activeProject(args.projectID ?? block?.projectID)
            let tagIDs = SavedTag.normalizedStorageIDs(args.tagIDStrings ?? [])
            let tags = try context.fetch(FetchDescriptor<SavedTag>()).filter { !$0.isArchived }
            guard tagIDs.allSatisfy({ value in tags.contains { $0.id == UUID(uuidString: value) } }) else { throw AnchorCommandError.reference }
            guard controller.start(goal: goal, intent: args.intent!, minutes: args.minutes!, project: project,
                                   notes: block?.recordedNotes ?? "", tagIDStrings: tagIDs, planBlock: block) != nil else { throw AnchorCommandError.save }
            return
        }
        guard let session = controller.session, session.id == command.expectedSessionID else { throw AnchorCommandError.sessionState }
        guard command.action == .dismissCapture || !controller.isCapturing else { throw AnchorCommandError.protected }
        switch command.action {
        case .pause:
            guard controller.isRunning else { throw AnchorCommandError.sessionState }
            controller.pause()
            guard controller.isPaused else { throw AnchorCommandError.save }
        case .resume:
            guard controller.isPaused else { throw AnchorCommandError.sessionState }
            controller.resume()
            guard controller.isRunning && controller.isCapturing else { throw AnchorCommandError.save }
        case .extend:
            guard controller.isRunning, session.plannedSeconds > 0,
                  session.plannedSeconds <= Int.max - args.minutes! * 60 else { throw AnchorCommandError.sessionState }
            let expected = session.plannedSeconds + args.minutes! * 60
            controller.extend(byMinutes: args.minutes!)
            guard session.plannedSeconds == expected && controller.isRunning else { throw AnchorCommandError.save }
        case .end:
            guard controller.end(reason: args.reason ?? .endedEarly) else { throw AnchorCommandError.save }
        case .capture:
            controller.beginManualCapture()
            guard controller.isCapturing else { throw AnchorCommandError.save }
        case .dismissCapture:
            guard controller.isCapturing else { throw AnchorCommandError.sessionState }
            guard !controller.hasCaptureDraft else { throw AnchorCommandError.protected }
            controller.dismissCapture()
            guard !controller.isCapturing else { throw AnchorCommandError.save }
        default: throw AnchorCommandError.invalidArguments
        }
    }

    private func activeProject(_ id: UUID?) throws -> Project? {
        guard let id else { return nil }
        guard let value = try context.fetch(FetchDescriptor<Project>()).first(where: { $0.id == id && !$0.isArchived }) else { throw AnchorCommandError.reference }
        return value
    }

    private func executePlanner(_ command: AnchorDeviceCommand, now: Date) throws -> [UUID] {
        let args = command.args
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = args.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        let service = DayPlanService(context: context, calendar: calendar)
        switch command.action {
        case .copyDay:
            let selection = args.entryIDs.map(Set.init)
            if let selection {
                let source = try context.fetch(FetchDescriptor<PlanBlock>()).filter {
                    !$0.isUnplannedTimeLog && calendar.isDate($0.plannedStart, inSameDayAs: args.sourceDay!)
                }
                guard selection.isSubset(of: Set(source.map(\.id))) else { throw AnchorCommandError.reference }
            }
            return try service.copyDay(from: args.sourceDay!, to: args.targetDay!, including: selection).map(\.id)
        case .materializeDay:
            guard calendar.startOfDay(for: args.day!) >= calendar.startOfDay(for: now) else { throw AnchorCommandError.protected }
            let before = Set(try context.fetch(FetchDescriptor<PlanBlock>()).map(\.id))
            return try service.materialize(day: args.day!).map(\.id).filter { !before.contains($0) }
        case .createBlock, .updateBlock, .deleteBlock:
            _ = try activeProject(args.projectID)
            return try service.applyAgentBlock(command, now: now, linkedReminderMutation: linkedReminderMutation)
        case .createTemplate, .updateTemplate, .archiveTemplate, .reconcileTemplate:
            _ = try activeProject(args.projectID)
            return try service.applyAgentTemplate(command, now: now)
        case .setThreeThingTitle, .setThreeThingDone:
            let day = AnchorNativeRecords.nativeDayKey(args.dayKey!)!
            let today = DailyChecklist.dateKey(for: now, timeZone: calendar.timeZone)
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now).map {
                DailyChecklist.dateKey(for: $0, timeZone: calendar.timeZone)
            }
            guard day == today || (command.action == .setThreeThingTitle && day == tomorrow) else {
                throw AnchorCommandError.protected
            }
            let store = ThreeThingsStore(container: context.container)
            if command.action == .setThreeThingTitle {
                return try store.applyAgentTitle(args.title!, slot: args.slot!, day: day, expectedVersion: args.expectedVersion!)
            }
            return try store.applyAgentDone(args.checked!, slot: args.slot!, day: day, expectedVersion: args.expectedVersion!)
        case .updateSessionMetadata, .updateDistractionMetadata:
            return try AnchorNativeMetadataEditor(context: ModelContext(context.container)).apply(command, now: now)
        case .addChecklistItem, .renameChecklistItem, .removeChecklistItem, .setChecklistChecked, .setChecklistNumber:
            guard let url = AnchorNativeRecords.plannerStoreURL(context.container) else { throw AnchorCommandError.protected }
            let store = DailyChecklistStore(storeURL: url, container: context.container)
            return try store.applyAgent(command, day: AnchorNativeRecords.nativeDayKey(args.dayKey!)!, now: now, timeZone: calendar.timeZone)
        case .createActualEntry, .updateActualEntry, .deleteActualEntry:
            guard let url = AnchorNativeRecords.plannerStoreURL(context.container) else { throw AnchorCommandError.protected }
            return try DayLedgerStore(storeURL: url, container: context.container).applyAgent(command)
        case .createTimeLog, .updateTimeLog, .deleteTimeLog:
            guard let url = AnchorNativeRecords.plannerStoreURL(context.container) else { throw AnchorCommandError.protected }
            _ = try activeProject(args.projectID)
            return try service.applyAgentTimeLog(command, now: now, ledger: DayLedgerStore(storeURL: url, container: context.container))
        case .setHabitCompleted, .placeHabit, .recordDayConfirmation:
            return try AnchorPlannerDayCommands.make(context: context, dayKey: args.dayKey!, timeZone: args.timeZone!).apply(command, now: now)
        case .savePlannerCheckIn:
            guard let url = AnchorNativeRecords.plannerStoreURL(context.container), let id = args.blockID else { throw AnchorCommandError.protected }
            let matches = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }))
            guard matches.count == 1, let block = matches.first else { throw AnchorCommandError.reference }
            guard abs(block.updatedAt.timeIntervalSince(args.expectedUpdatedAt!)) < 0.001 else { throw AnchorCommandError.stale }
            return try PlannerCheckInStore(storeURL: url, container: context.container).applyAgent(command, block: block)
        default: throw AnchorCommandError.invalidArguments
        }
    }
}
#endif
