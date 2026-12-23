#if !os(watchOS)
import Foundation
import SwiftData

/// Product-owned, allowlisted results for the signed native transport. The
/// transport's job and claim identity remain in PersonalSyncKit.
public enum AnchorNativeExecutionResult: Equatable, Sendable {
    case read(String)
    case applied(String)
    case rejected(String, resultJSON: String? = nil)
    case indeterminate(String)
}

@MainActor
struct AnchorNativeExecutionAdapter {
    static let capabilities = ["anchor_get_native_state", "anchor_get_native_plan_block", "anchor_get_native_records",
                               "anchor_get_three_things", "anchor_get_checklist", "anchor_get_planner_day", "anchor_get_native_analytics",
                               "anchor_execute_command"]

    let context: ModelContext
    let controller: FocusController
    let deviceID: UUID
    let generation: UUID
    let spool: AnchorDeviceReceiptSpool
    var linkedReminderMutation: LinkedReminderMutationHandler?

    static func mayUseStore(_ container: ModelContainer) -> Bool {
        guard container.configurations.count == 1,
              let configuration = container.configurations.first else { return false }
        return !configuration.isStoredInMemoryOnly && configuration.allowsSave &&
            configuration.cloudKitContainerIdentifier == AnchorStore.cloudKitIdentifier &&
            !DemoData.isRequested && !CloudKitSchemaSeed.isRequested && AnchorStore.privateNoteStorageWarning == nil
    }

    /// The enrollment ID is a 256-bit server-issued lowercase hexadecimal
    /// identifier. Its first 128 bits form a stable, independent consent UUID
    /// for the existing command executor; it is never exported in a result.
    static func generation(for enrollmentID: String) -> UUID? {
        let bytes = Array(enrollmentID.utf8)
        guard bytes.count == 64, bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let segments = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
        return UUID(uuidString: segments.map { String(decoding: bytes[$0], as: UTF8.self) }.joined(separator: "-"))
    }

    func execute(tool: String, argsJSON: String, expiresAt: Date,
                 authorized: () -> Bool) -> AnchorNativeExecutionResult {
        let now = Date()
        guard authorized() else { return .rejected(AnchorCommandError.consent.rawValue) }
        guard expiresAt > now, expiresAt.timeIntervalSince(now) <= 300 else { return .rejected(AnchorCommandError.expired.rawValue) }
        guard argsJSON.utf8.count <= 12_000,
              let data = argsJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .rejected(AnchorCommandError.invalidArguments.rawValue)
        }

        switch tool {
        case "anchor_get_native_state":
            guard object.isEmpty else { return .rejected(AnchorCommandError.invalidArguments.rawValue) }
            return state()
        case "anchor_get_native_plan_block":
            guard Set(object.keys) == ["id"], let rawID = object["id"] as? String,
                  let id = UUID(uuidString: rawID) else { return .rejected(AnchorCommandError.invalidArguments.rawValue) }
            return planBlock(id: id)
        case "anchor_get_native_records":
            guard canReadCommittedState else { return .rejected(AnchorCommandError.unsaved.rawValue) }
            do {
                let query = try JSONDecoder().decode(AnchorNativeRecords.Query.self, from: data)
                let interval = try query.validate(keys: Set(object.keys))
                return .read(try AnchorNativeRecords(context: ModelContext(context.container)).read(query, interval: interval))
            } catch is DecodingError {
                return .rejected(AnchorCommandError.invalidArguments.rawValue)
            } catch {
                return .rejected((error as? AnchorCommandError ?? .save).rawValue)
            }
        case "anchor_get_three_things":
            guard Set(object.keys) == ["day"], let day = object["day"] as? String,
                  let nativeDay = AnchorNativeRecords.nativeDayKey(day) else { return .rejected(AnchorCommandError.invalidArguments.rawValue) }
            guard canReadCommittedState else { return .rejected(AnchorCommandError.unsaved.rawValue) }
            do {
                let snapshot = try ThreeThingsStore(container: context.container).agentRead(day: nativeDay)
                var result = AnchorNativeRecords.threeThingsSnapshot(snapshot)
                result["version"] = try AnchorNativeRecords.threeThingsVersion(snapshot)
                return .read(try Self.encode(result))
            } catch {
                return .rejected((error as? AnchorCommandError ?? .save).rawValue)
            }
        case "anchor_get_checklist":
            guard Set(object.keys).isSubset(of: ["day", "offset", "limit"]), let day = object["day"] as? String,
                  let nativeDay = AnchorNativeRecords.nativeDayKey(day), let query = try? JSONDecoder().decode(ChecklistQuery.self, from: data),
                  (0...10_000).contains(query.offset ?? 0), (1...20).contains(query.limit ?? 10),
                  !object.keys.contains("offset") || query.offset != nil, !object.keys.contains("limit") || query.limit != nil else {
                return .rejected(AnchorCommandError.invalidArguments.rawValue)
            }
            guard canReadCommittedState else { return .rejected(AnchorCommandError.unsaved.rawValue) }
            guard let url = AnchorNativeRecords.plannerStoreURL(context.container) else { return .rejected(AnchorCommandError.protected.rawValue) }
            do {
                var snapshot = try DailyChecklistStore(storeURL: url, container: context.container).agentRead(day: nativeDay)
                guard let items = snapshot["items"] as? [[String: Any]] else { throw AnchorCommandError.save }
                let offset = query.offset ?? 0
                let available = items.dropFirst(offset)
                var count = min(available.count, query.limit ?? 10)
                repeat {
                    snapshot["items"] = Array(available.prefix(count))
                    snapshot["nextOffset"] = available.count > count ? offset + count : NSNull() as Any
                    let bytes = try AnchorNativeRecords.bytes(snapshot)
                    if bytes.count <= 12_000 { return .read(String(decoding: bytes, as: UTF8.self)) }
                    count -= 1
                } while count > 0
                throw AnchorCommandError.protected
            } catch {
                return .rejected((error as? AnchorCommandError ?? .save).rawValue)
            }
        case "anchor_get_planner_day":
            guard Set(object.keys).isSubset(of: ["day", "timeZone", "habitID"]), let day = object["day"] as? String,
                  let zone = object["timeZone"] as? String, let query = try? JSONDecoder().decode(PlannerDayQuery.self, from: data),
                  !object.keys.contains("habitID") || query.habitID != nil else { return .rejected(AnchorCommandError.invalidArguments.rawValue) }
            guard canReadCommittedState else { return .rejected(AnchorCommandError.unsaved.rawValue) }
            do {
                let commands = try AnchorPlannerDayCommands.make(context: ModelContext(context.container), dayKey: day, timeZone: zone)
                return .read(try Self.encode(commands.read(habitID: query.habitID)))
            } catch {
                return .rejected((error as? AnchorCommandError ?? .save).rawValue)
            }
        case "anchor_get_native_analytics":
            guard canReadCommittedState else { return .rejected(AnchorCommandError.unsaved.rawValue) }
            do {
                let query = try JSONDecoder().decode(AnchorNativeAnalytics.Query.self, from: data)
                return .read(try AnchorNativeAnalytics(context: ModelContext(context.container)).read(query, keys: Set(object.keys)))
            } catch is DecodingError {
                return .rejected(AnchorCommandError.invalidArguments.rawValue)
            } catch {
                return .rejected((error as? AnchorCommandError ?? .save).rawValue)
            }
        case "anchor_execute_command":
            let command: AnchorDeviceCommand
            do {
                command = try decodeCommand(data: data, object: object, issuedAt: now, expiresAt: expiresAt)
                try command.validate(deviceID: deviceID, generation: generation, now: now)
            } catch {
                return .rejected((error as? AnchorCommandError ?? .invalidArguments).rawValue)
            }
            return executeCommand(command, authorized: authorized)
        default:
            return .rejected(AnchorCommandError.invalidArguments.rawValue)
        }
    }

    private struct PlannerDayQuery: Decodable {
        let habitID: UUID?
    }

    private struct ChecklistQuery: Decodable {
        let offset: Int?
        let limit: Int?
    }

    private struct CommandEnvelope: Decodable {
        let id: UUID
        let action: AnchorDeviceCommand.Action
        let expectedSessionID: UUID?
        let confirm: Bool
    }

    private func decodeCommand(data: Data, object: [String: Any], issuedAt: Date, expiresAt: Date) throws -> AnchorDeviceCommand {
        guard Set(object.keys) == ["id", "action", "expectedSessionID", "args", "confirm"],
              let args = object["args"] as? [String: Any] else { throw AnchorCommandError.invalidArguments }
        let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: data)
        guard envelope.confirm else { throw AnchorCommandError.invalidArguments }
        let json = try Self.encode(args)
        return AnchorDeviceCommand(id: envelope.id, targetDeviceID: deviceID, consentGeneration: generation,
            action: envelope.action, issuedAt: issuedAt, expiresAt: expiresAt, expectedSessionID: envelope.expectedSessionID,
            args: try AnchorDeviceCommand.Arguments.decode(json, action: envelope.action))
    }

    private func state() -> AnchorNativeExecutionResult {
        // Fail closed if the controller and persisted active-session state
        // disagree. Reading status does not migrate notes or modify the store.
        guard canReadCommittedState else { return .rejected(AnchorCommandError.unsaved.rawValue) }
        let running = SessionState.running.rawValue
        let paused = SessionState.paused.rawValue
        do {
            let committed = ModelContext(context.container)
            var descriptor = FetchDescriptor<FocusSession>(predicate: #Predicate {
                $0.stateRaw == running || $0.stateRaw == paused
            })
            descriptor.fetchLimit = 2
            let active = try committed.fetch(descriptor)
            guard active.count <= 1, active.first?.id == controller.session?.id,
                  active.first?.state == controller.session?.state else {
                return .rejected(AnchorCommandError.sessionState.rawValue)
            }
            return .read(try Self.encode([
                "activeSessionID": controller.session?.id.uuidString as Any? ?? NSNull(),
                "sessionState": controller.session?.state.rawValue ?? "idle",
                "capturePresented": controller.isCapturing,
                "capabilities": AnchorDeviceCommand.Action.allCases.map(\.rawValue),
            ]))
        } catch {
            return .rejected(AnchorCommandError.save.rawValue)
        }
    }

    private func planBlock(id: UUID) -> AnchorNativeExecutionResult {
        // Read only committed records. Pending owner edits must not supply an
        // optimistic version or disclose text that has not been saved.
        guard canReadCommittedState else { return .rejected(AnchorCommandError.unsaved.rawValue) }
        do {
            var descriptor = FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 2
            let committed = ModelContext(context.container)
            let matches = try committed.fetch(descriptor)
            guard matches.count == 1, let block = matches.first else { return .rejected(AnchorCommandError.reference.rawValue) }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let version = formatter.string(from: block.updatedAt)
            let fields: [String: Any] = [
                "title": block.title,
                "plannedStart": formatter.string(from: block.plannedStart),
                "plannedSeconds": block.plannedSeconds,
                "kindRaw": block.kindRaw,
                "flexibilityRaw": block.flexibilityRaw,
                "stateRaw": block.stateRaw,
                "updatedAt": version,
                "projectID": block.projectID?.uuidString as Any? ?? NSNull(),
                "templateID": block.templateID?.uuidString as Any? ?? NSNull(),
                "templateOccurrenceDay": block.templateOccurrenceDay.map(formatter.string(from:)) as Any? ?? NSNull(),
                "isTemplateOverride": block.isTemplateOverride,
            ]
            return .read(try Self.encode(["id": block.id.uuidString, "version": version, "expectedUpdatedAt": version, "data": fields]))
        } catch {
            return .rejected((error as? AnchorCommandError ?? .save).rawValue)
        }
    }

    private var canReadCommittedState: Bool {
        !context.hasChanges || AnchorDeviceCommandExecutor.hasOnlyAutomaticPresenceChanges(in: context)
    }

    private func executeCommand(_ command: AnchorDeviceCommand, authorized: () -> Bool) -> AnchorNativeExecutionResult {
        let initial = AnchorDeviceReceipt(command: command, controller: controller)
        var executionStarted = false
        do {
            guard let receipt = try spool.executeFallbackReserved(initial, authorize: authorized, apply: {
                executionStarted = true
                return AnchorDeviceCommandExecutor(controller: controller, context: context, linkedReminderMutation: linkedReminderMutation)
                    .execute(command, deviceID: deviceID, generation: generation)
            }) else {
                // A direct queue or previous fallback has reserved this ID.
                // Only that original transport may publish its exact receipt.
                return .indeterminate(AnchorCommandError.interrupted.rawValue)
            }
            switch receipt.status {
            case .applied:
                return .applied(try Self.encodeReceipt(receipt))
            case .failed:
                return .rejected(receipt.errorCode?.rawValue ?? AnchorCommandError.save.rawValue,
                                  resultJSON: try Self.encodeReceipt(receipt))
            case .unconfirmed:
                return .indeterminate(AnchorCommandError.interrupted.rawValue)
            }
        } catch {
            // The mutation may have committed before terminal receipt storage
            // or serialization failed. A contended shared lock could also
            // belong to an in-flight direct command with this same UUID.
            // Never signal definite rejection in either case.
            return executionStarted || error is AnchorDeviceReceiptSpool.LockFailure
                ? .indeterminate(AnchorCommandError.interrupted.rawValue)
                : .rejected((error as? AnchorCommandError ?? .save).rawValue)
        }
    }

    private static func encode(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard data.count <= 12_000 else { throw AnchorCommandError.protected }
        return String(decoding: data, as: UTF8.self)
    }

    private static func encodeReceipt(_ receipt: AnchorDeviceReceipt) throws -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let affected: [String: Any]? = receipt.result.map {
            // Bound the wire receipt below the 12 KiB transport limit while
            // preserving the complete affected count for large day copies.
            ["affectedRecordIDs": $0.affectedRecordIDs.prefix(250).map(\.uuidString), "affectedRecordCount": $0.affectedRecordCount]
        }
        return try encode([
            "id": receipt.commandID.uuidString,
            "action": receipt.action.rawValue,
            "status": receipt.status.rawValue,
            "completedAt": formatter.string(from: receipt.completedAt),
            "sessionID": receipt.sessionID?.uuidString as Any? ?? NSNull(),
            "sessionState": receipt.sessionState,
            "capturePresented": receipt.capturePresented,
            "result": affected as Any? ?? NSNull(),
            "errorCode": receipt.errorCode?.rawValue as Any? ?? NSNull(),
        ])
    }
}

public extension AnchorDeviceCommands {
    static var fallbackCapabilities: [String] { AnchorNativeExecutionAdapter.capabilities }
}
#endif
