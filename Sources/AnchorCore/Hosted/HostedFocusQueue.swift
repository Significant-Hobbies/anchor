#if !os(watchOS)
import Foundation

/// A local projection only. It never mutates the replicated session or its versions.
public struct HostedFocusDisplay: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let intent: String
    public var account: TimeAccount
    public var capturePending: Bool

    public init(id: UUID, intent: String, account: TimeAccount, capturePending: Bool) {
        self.id = id
        self.intent = intent
        self.account = account
        self.capturePending = capturePending
    }
}

public enum HostedFocusAction: Codable, Sendable {
    case start(intent: String, minutes: Int, goal: UUID?, project: UUID?, tags: [String], block: UUID?, planVersion: String?)
    case pause, resume, extend, dismissCapture, end
    case capture(id: UUID, kind: String?, tags: [String], continuing: Bool)
}

/// Persisted in the owner/epoch/device ledger. Only the head can be submitted.
/// A dependent command gets versions from its predecessor's receipt, never
/// from a later read that might include changes made by another device.
struct HostedFocusQueue: Codable {
    struct Command: Codable {
        let requestID: String
        let sessionID: UUID
        let action: HostedFocusAction
        let privateNote: String?
    }

    var display: HostedFocusDisplay?
    var timerVersion: String
    var sessionVersion: String?
    var sequence: Int64 = 0
    var commands: [Command] = []

    mutating func append(_ action: HostedFocusAction, expected: UUID?, note: String?, now: Date) throws {
        let invalid = AnchorHostedReplicaLedger.LedgerError.invalidState
        guard display?.id == expected, commands.count < 128 else { throw invalid }
        let id = expected ?? UUID()
        if case .capture = action {
            guard (note?.utf8.count ?? 0) <= 100_000 else { throw invalid }
        } else if note != nil { throw invalid }
        switch action {
        case let .start(intent, minutes, _, _, tags, block, version):
            guard display == nil, (0...1440).contains(minutes), tags.count <= 50,
                !intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, intent.utf16.count <= 240,
                (block == nil) == (version == nil) else { throw invalid }
            display = .init(id: id, intent: intent, account: .init(plannedSeconds: minutes * 60, runningSince: now),
                            capturePending: false)
        default:
            guard var active = display else { throw invalid }
            switch action {
            case .pause where active.account.isRunning && !active.capturePending:
                active.account.pause(at: now)
            case .resume where !active.account.isRunning && !active.capturePending:
                active.account.resume(at: now)
                active.capturePending = true
            case .extend where active.account.isRunning && !active.account.isOpenEnded && !active.capturePending:
                active.account.extend(by: 300)
            case .dismissCapture where active.capturePending:
                active.capturePending = false
            case .capture(_, _, let tags, _) where tags.count <= 50:
                active.capturePending = false
            case .end where !active.capturePending:
                break
            default: throw invalid
            }
            switch action {
            case .end, .capture(_, _, _, false): display = nil
            default: display = active
            }
        }
        commands.append(.init(requestID: UUID().uuidString.lowercased(), sessionID: id, action: action, privateNote: note))
    }

    func arguments() throws -> [String: Any] {
        guard let head = commands.first else { throw AnchorHostedReplicaLedger.LedgerError.invalidState }
        var args: [String: Any] = ["sessionID": head.sessionID.uuidString.lowercased(), "requestId": head.requestID,
                                   "confirm": true, "expectedTimerVersion": timerVersion]
        if let sessionVersion { args["expectedSessionVersion"] = sessionVersion }
        switch head.action {
        case let .start(intent, minutes, goal, project, tags, block, version):
            args["action"] = "start_focus"
            args["minutes"] = minutes
            args["intent"] = intent
            args["goalID"] = goal?.uuidString.lowercased()
            args["projectID"] = project?.uuidString.lowercased()
            args["tagIDStrings"] = tags
            args["planBlockID"] = block?.uuidString.lowercased()
            args["expectedPlanVersion"] = version
        case .pause: args["action"] = "pause_focus"
        case .resume: args["action"] = "resume_focus"
        case .extend: args["action"] = "extend_focus"; args["minutes"] = 5
        case .dismissCapture: args["action"] = "dismiss_capture"
        case .end: args["action"] = "end_focus"
        case let .capture(id, kind, tags, continuing):
            args["action"] = "record_distraction"
            args["distractionID"] = id.uuidString.lowercased()
            args["kind"] = kind
            args["tagIDStrings"] = tags
            args["didReturnToFocus"] = continuing
        }
        return args
    }

    mutating func acknowledge(_ receipt: AnchorHostedReplicaLedger.SemanticReceipt) throws {
        guard let head = commands.first, receipt.sequence >= sequence,
              let timer = receipt.records.first(where: { $0.kind == "timerState" && $0.id == "active" && $0.payload != nil })
        else { throw AnchorHostedReplicaLedger.LedgerError.inconsistentReceipt }
        let session = receipt.records.first {
            $0.kind == "focusSession" && $0.id == head.sessionID.uuidString.lowercased() && $0.payload != nil
        }
        switch head.action {
        case .end, .capture(_, _, _, false): sessionVersion = nil
        case .dismissCapture, .capture: break
        default:
            guard let session else { throw AnchorHostedReplicaLedger.LedgerError.inconsistentReceipt }
            sessionVersion = session.version
        }
        timerVersion = timer.version
        sequence = receipt.sequence
        commands.removeFirst()
    }
}
#endif
