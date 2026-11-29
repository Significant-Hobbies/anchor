#if os(macOS)
import Foundation
import os

/// A device-local journal. Its API accepts only operation names, outcomes,
/// timing and numeric system diagnostics. Planner content cannot enter it.
@MainActor
public final class AnchorDiagnostics {
    public enum Operation: String, Codable {
        case checklistSave, checklistAnalysisLoad, actualSave
    }

    enum Outcome: String, Codable {
        case started, succeeded, rejected, failed
    }

    struct Event: Codable {
        let operation: Operation
        let outcome: Outcome
        let timestamp: Date
        let elapsedMilliseconds: Int?
        let launchID: UUID
    }

    public struct SystemEntry: Codable, Equatable, Sendable {
        public let periodEndMilliseconds: Int64
        public let crashes: Int
        public let signals: [Int]
        public let hangMilliseconds: [Int]

        public init(periodEnd: Date, crashes: Int, signals: [Int], hangMilliseconds: [Int]) {
            periodEndMilliseconds = Int64((periodEnd.timeIntervalSince1970 * 1_000).rounded())
            self.crashes = crashes
            self.signals = signals
            self.hangMilliseconds = hangMilliseconds
        }
    }

    struct Journal: Codable {
        var events: [Event] = []
        var system: [SystemEntry] = []
    }

    private struct Export: Encodable {
        let formatVersion = 1
        let exportedAt = Date()
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let systemVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let localWriteFailed: Bool
        let journal: Journal
    }

    public static let shared: AnchorDiagnostics = {
        let directory = DemoData.isRequested || CloudKitSchemaSeed.isRequested
            ? URL.temporaryDirectory.appending(path: "anchor-test-diagnostics-" + UUID().uuidString)
            : AnchorStore.storeURL().appendingPathExtension("diagnostics")
        return AnchorDiagnostics(directory: directory)
    }()
    private let directory: URL
    private let launchID = UUID()
    private let signposter = OSSignposter(subsystem: "com.significanthobbies.anchor", category: "diagnostics")
    private var journal: Journal
    private var writeFailed = false
    private var directoryReady = false

    init(directory: URL) {
        self.directory = directory
        let file = directory.appending(path: "journal.json")
        if let data = try? Data(contentsOf: file),
           let journal = try? Self.decoder().decode(Journal.self, from: data) {
            self.journal = journal
        } else {
            journal = Journal()
        }
    }

    public func measure<T>(_ operation: Operation, _ work: () throws -> T) rethrows -> T {
        append(operation, outcome: .started)
        // A save can terminate the process before the completion event.
        if operation != .checklistAnalysisLoad { persist() }
        let interval = signposter.beginInterval("Anchor operation", id: signposter.makeSignpostID(), "\(operation.rawValue, privacy: .public)")
        let start = ContinuousClock.now
        var outcome: Outcome = .failed
        defer {
            let elapsed = start.duration(to: .now).components
            let milliseconds = Int(elapsed.seconds) * 1_000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
            signposter.endInterval("Anchor operation", interval)
            append(operation, outcome: outcome, milliseconds: milliseconds)
            persist()
        }
        do {
            let result = try work()
            outcome = .succeeded
            return result
        } catch {
            if error is DailyChecklistStore.EditError { outcome = .rejected }
            throw error
        }
    }

    public func addSystemEntries(_ entries: [SystemEntry]) {
        let unseen = entries.filter { !journal.system.contains($0) }
        guard !unseen.isEmpty else { return }
        for entry in unseen where !journal.system.contains(entry) { journal.system.append(entry) }
        journal.system.sort { $0.periodEndMilliseconds < $1.periodEndMilliseconds }
        if journal.system.count > 24 { journal.system.removeFirst(journal.system.count - 24) }
        persist()
    }

    public func export() throws -> Data {
        let encoder = Self.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Export(localWriteFailed: writeFailed, journal: journal))
    }

    private func append(_ operation: Operation, outcome: Outcome, milliseconds: Int? = nil) {
        journal.events.append(Event(operation: operation, outcome: outcome, timestamp: Date(),
                                    elapsedMilliseconds: milliseconds, launchID: launchID))
        if journal.events.count > 200 { journal.events.removeFirst(journal.events.count - 200) }
    }

    private func persist() {
        do {
            if !directoryReady {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                var localDirectory = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try localDirectory.setResourceValues(values)
                directoryReady = true
            }
            let data = try Self.encoder().encode(journal)
            try data.write(to: directory.appending(path: "journal.json"), options: .atomic)
            writeFailed = false
        } catch {
            directoryReady = false
            writeFailed = true
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
#endif
