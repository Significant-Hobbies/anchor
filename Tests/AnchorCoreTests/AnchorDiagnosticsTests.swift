#if os(macOS)
import Foundation
import Testing
@testable import AnchorCore

@MainActor
struct AnchorDiagnosticsTests {
    @Test func journalSurvivesRelaunchAndExportsOnlyDiagnosticFields() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let diagnostics = AnchorDiagnostics(directory: directory)
        let privateText = "Private fixture item"
        diagnostics.measure(.checklistSave) { #expect(privateText.count > 0) }
        #expect(throws: CocoaError.self) {
            try diagnostics.measure(.checklistAnalysisLoad) {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: privateText])
            }
        }
        let reading = AnchorDiagnostics.SystemEntry(periodEnd: .now, crashes: 1, signals: [6], hangMilliseconds: [500])
        diagnostics.addSystemEntries([reading, reading])

        let reopened = AnchorDiagnostics(directory: directory)
        reopened.addSystemEntries([reading])
        #expect(throws: DailyChecklistStore.EditError.dateClosed) {
            try reopened.measure(.checklistSave) { throw DailyChecklistStore.EditError.dateClosed }
        }
        let data = try reopened.export()
        let record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let journal = try #require(record["journal"] as? [String: Any])
        let events = try #require(journal["events"] as? [[String: Any]])
        let system = try #require(journal["system"] as? [[String: Any]])
        #expect(events.compactMap { $0["outcome"] as? String } == ["started", "succeeded", "started", "failed", "started", "rejected"])
        #expect(events[1]["elapsedMilliseconds"] is Int)
        #expect(system.count == 1)
        #expect(!String(decoding: data, as: UTF8.self).contains(privateText))
        #expect(record["localWriteFailed"] as? Bool == false)
    }
}
#endif
