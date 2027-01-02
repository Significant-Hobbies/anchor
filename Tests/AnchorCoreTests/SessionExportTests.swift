import Foundation
import SwiftData
import Testing

@testable import AnchorCore

@MainActor
@Suite("Session export")
struct SessionExportTests {
    @Test("Legacy rates stay inert across session JSON")
    func legacyRatesAreNotReported() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchor-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appending(path: "Anchor.store")
        let container = try AnchorStore.makeContainer(kind: .localOnly, url: storeURL)
        let context = ModelContext(container)
        let project = Project(name: "Anchor", hourlyRate: 125, currencyCode: "EUR")
        let tag = SavedTag(name: "deep")
        let session = FocusSession(
            goal: nil, intent: "Ship", project: project, tagIDStrings: [tag.storageID],
            hourlyRate: 125, currencyCode: "EUR", plannedSeconds: 1800, startedAt: Fixture.day0
        )
        session.state = .finished
        session.endReason = .completed
        session.endedAt = Fixture.day0.addingTimeInterval(1800)
        session.runningSince = nil
        session.bankedSeconds = 1800
        session.computerActiveSeconds = 1200
        session.computerAwaySeconds = 600
        context.insert(project)
        context.insert(tag)
        context.insert(session)
        context.insert(MachineActivityDay(day: Fixture.day0, activeSeconds: 3600, trackedSeconds: 1200))
        try context.save()

        let json = try ExportBuilder().jsonData(from: context.sessionRecords(), now: Fixture.day0)
        let exported = try #require(JSONValue(jsonString: String(decoding: json, as: UTF8.self)))
        let exportedSession = try #require(exported["sessions"]?.arrayValue?.first)
        #expect(exportedSession["projectTitle"]?.stringValue == "Anchor")
        #expect(exportedSession["computerActiveSeconds"]?.doubleValue == 1200)
        #expect(exportedSession["hourlyRate"] == nil)
        #expect(exportedSession["currencyCode"] == nil)
    }
}

private extension JSONValue {
    var arrayValue: [JSONValue]? {
        if case .array(let values) = self { return values }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): value
        case .int(let value): Double(value)
        default: nil
        }
    }
}
