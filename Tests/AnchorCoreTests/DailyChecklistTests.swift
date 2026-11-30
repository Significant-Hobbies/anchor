import Foundation
import Testing
@testable import AnchorCore

struct DailyChecklistTests {
    @Test func textEntriesSurviveReopenAndHaveTheirOwnHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let store = DailyChecklistStore(storeURL: url)
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z"))
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let today = "2026-11-30"
        let yesterday = "2026-11-29"
        let text = try #require(store.add("Reflection", kind: .text).items.last)
        let check = try #require(store.add("Reflection").items.first { $0.kind == .checkbox })
        let number = try #require(store.add("Reflection", kind: .number).items.first { $0.kind == .number })
        #expect(text.kind == .text && !text.isLogged(on: today))
        #expect(throws: DailyChecklistStore.EditError.wrongItemKind) {
            try store.setText("No", itemID: check.id, on: today, now: { now }, timeZone: { zone })
        }
        #expect(throws: DailyChecklistStore.EditError.dateClosed) {
            try store.setText("No", itemID: text.id, on: "2026-11-28", now: { now }, timeZone: { zone })
        }
        _ = try store.setText("  Walked outside 🌿\nFelt good.\n ", itemID: text.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setText("Read a chapter", itemID: text.id, on: yesterday, now: { now }, timeZone: { zone })
        _ = try store.setNumber(0, itemID: number.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setChecked(true, itemID: check.id, on: today, now: { now }, timeZone: { zone })

        let reopened = try DailyChecklistStore(storeURL: url).load()
        let entry = try #require(reopened.items.first { $0.id == text.id })
        #expect(entry.text(on: today) == "Walked outside 🌿\nFelt good.")
        #expect(entry.text(on: yesterday) == "Read a chapter")
        #expect(entry.isLogged(on: today))
        #expect(entry.weekResult(ending: now, timeZone: zone) == .written(days: 2))
        let period = DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        let history = reopened.history(in: period, timeZone: zone)
        #expect(history.days.first?.items.map(\.kind) == [.checkbox, .number, .text])
        #expect(history.days.first?.items.last?.text == "Walked outside 🌿\nFelt good.")
        #expect(history.completions == 1 && history.daysWithChecks == 1)
        #expect(history.numbers.first?.average == 0)

        let cleared = try store.setText(" \n ", itemID: text.id, on: today, now: { now }, timeZone: { zone })
        #expect(cleared.items.first { $0.id == text.id }?.isLogged(on: today) == false)
        #expect(cleared.items.first { $0.id == text.id }?.kind == .text)
        let removed = try store.remove(text.id)
        #expect(removed.history(in: period, timeZone: zone).days.last?.items.first?.text == "Read a chapter")
    }

    @Test func textHistoryStaysPrivateAndIndependentOfTheOldChecklistFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let store = DailyChecklistStore(storeURL: url)
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z"))
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let today = "2026-11-30"
        let base = url.appendingPathExtension("daily-checklist.json")
        let privateFolder = url.appendingPathExtension("daily-checklist-text")
        let privateFile = privateFolder.appendingPathComponent("entries.json")
        let check = try #require(store.add("Walk").items.first)
        let oldBytes = try Data(contentsOf: base)
        let first = try #require(store.add("Daily note", kind: .text).items.last)
        let second = try #require(store.add("Daily note", kind: .text).items.last)
        _ = try store.setText("First", itemID: first.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.remove(first.id)
        _ = try store.setText("Second", itemID: second.id, on: today, now: { now }, timeZone: { zone })
        let interval = DateInterval(start: now, end: now)
        let duplicateTitles = try store.load().history(in: interval, timeZone: zone)
        #expect(Set(duplicateTitles.days.first?.items.compactMap(\.text) ?? []) == ["First", "Second"])
        _ = try store.rename(second.id, to: "Second note")
        #expect(try Data(contentsOf: base) == oldBytes)
        #expect(try privateFolder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let history = try store.load().history(in: interval, timeZone: zone)
        #expect(history.days.first?.items.map(\.title) == ["Daily note", "Second note"])
        #expect(history.days.first?.items.compactMap(\.text) == ["First", "Second"])

        struct LegacyFile: Codable {
            struct Item: Codable {
                let id: UUID
                let title: String
                var checkedDates: Set<String>
            }
            var items: [Item]
        }
        var legacy = try JSONDecoder().decode(LegacyFile.self, from: Data(contentsOf: base))
        #expect(legacy.items.map(\.id) == [check.id])
        legacy.items[0].checkedDates.insert(today)
        try JSONEncoder().encode(legacy).write(to: base, options: .atomic)
        let reopened = try store.load()
        #expect(reopened.items.first?.isChecked(on: today) == true)
        #expect(reopened.history(in: interval, timeZone: zone).days.first?.items.compactMap(\.text) == ["First", "Second"])

        let invalid = Data("{".utf8)
        try invalid.write(to: privateFile)
        let available = try store.loadAvailable()
        #expect(available.textStorage == .unreadable)
        #expect(available.checklist.items.first?.isChecked(on: today) == true)
        _ = try store.setChecked(false, itemID: check.id, on: today, now: { now }, timeZone: { zone })
        #expect(try Data(contentsOf: privateFile) == invalid)
        let preserved = try Data(contentsOf: base)
        try invalid.write(to: base)
        #expect(throws: DecodingError.self) { try store.recoverText() }
        #expect(try Data(contentsOf: base) == invalid && Data(contentsOf: privateFile) == invalid)
        try preserved.write(to: base)
        let recovered = try store.recoverText()
        #expect(recovered.items.map(\.id) == [check.id])
        #expect(recovered.items.first?.isChecked(on: today) == false)
        let copies = try FileManager.default.contentsOfDirectory(at: privateFolder, includingPropertiesForKeys: nil)
        let backup = try #require(copies.first { $0.pathExtension == "unreadable" })
        #expect(try Data(contentsOf: backup) == invalid)
        #expect(try privateFolder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func dailyNotesKeepTheirOwnDatesAndFollowReadingsIntoHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let store = DailyChecklistStore(storeURL: url)
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z"))
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let today = "2026-11-30"
        let yesterday = "2026-11-29"
        let check = try #require(store.add("Walk").items.last)
        let number = try #require(store.add("Learning hours", kind: .number).items.last)
        let legacy = try #require(store.add("Reflection", kind: .text).items.last)
        _ = try store.setText("Existing answer", itemID: legacy.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setChecked(true, itemID: check.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setNumber(0, itemID: number.id, on: today, now: { now }, timeZone: { zone })
        let structuredFile = url.appendingPathExtension("daily-checklist.json")
        let structuredBytes = try Data(contentsOf: structuredFile)

        _ = try store.setNote("  Went outside. ", itemID: check.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setNote("Weather changed.", itemID: check.id, on: yesterday, now: { now }, timeZone: { zone })
        _ = try store.setNote("Rest day.", itemID: number.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setNote("No time.", itemID: number.id, on: yesterday, now: { now }, timeZone: { zone })
        #expect(try Data(contentsOf: structuredFile) == structuredBytes)
        #expect(throws: DailyChecklistStore.EditError.dateClosed) {
            try store.setNote("Closed", itemID: check.id, on: "2026-11-28", now: { now }, timeZone: { zone })
        }

        let reopened = try DailyChecklistStore(storeURL: url).load()
        let reopenedLegacy = try #require(reopened.items.first { $0.id == legacy.id })
        #expect(reopened.note(on: today, for: reopenedLegacy) == "Existing answer")
        #expect(reopened.note(on: yesterday, for: check) == "Weather changed.")
        let period = DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        let history = reopened.history(in: period, timeZone: zone)
        let checked = try #require(history.days.first?.items.first { $0.id == check.id })
        let measured = try #require(history.days.first?.items.first { $0.id == number.id })
        #expect(checked.isChecked && checked.text == "Went outside.")
        #expect(measured.number == 0 && measured.text == "Rest day.")
        #expect(history.days.last?.items.compactMap(\.text) == ["No time.", "Weather changed."])
        #expect(history.completions == 1 && history.daysWithChecks == 1)
        #expect(history.numbers.first?.count == 1 && history.numbers.first?.average == 0)

        _ = try store.setNote("Updated reflection", itemID: legacy.id, on: today, now: { now }, timeZone: { zone })
        let withLegacyCheck = try store.setChecked(true, itemID: legacy.id, on: today, now: { now }, timeZone: { zone })
        let legacyReading = try #require(withLegacyCheck.history(in: period, timeZone: zone).days.first?.items.first { $0.id == legacy.id })
        #expect(legacyReading.isChecked && legacyReading.text == "Updated reflection")

        let cleared = try store.setNote(" ", itemID: number.id, on: today, now: { now }, timeZone: { zone })
        #expect(cleared.note(on: today, for: number) == nil)
        #expect(cleared.note(on: yesterday, for: number) == "No time.")
        #expect(cleared.history(in: period, timeZone: zone).numbers.first?.average == 0)

        _ = try store.setChecked(false, itemID: check.id, on: today, now: { now }, timeZone: { zone })
        let removed = try store.remove(check.id)
        #expect(removed.history(in: period, timeZone: zone).days.last?.items.last?.text == "Weather changed.")

        let notesFile = url.appendingPathExtension("daily-checklist-text").appendingPathComponent("notes.json")
        let invalid = Data("{".utf8)
        try invalid.write(to: notesFile)
        let available = try store.loadAvailable()
        #expect(available.textStorage == .unreadable)
        let availableLegacy = try #require(available.checklist.items.first { $0.id == legacy.id })
        #expect(available.checklist.note(on: today, for: availableLegacy) == "Updated reflection")
        _ = try store.setNumber(2, itemID: number.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setNote("Revised reflection", itemID: legacy.id, on: today, now: { now }, timeZone: { zone })
        let empty = try #require(store.add("Unlogged").items.last(where: { $0.kind == .checkbox }))
        #expect(throws: DecodingError.self) { try store.remove(empty.id) }
        _ = try store.remove(number.id)
        #expect(try Data(contentsOf: notesFile) == invalid)

        let recovered = try store.recoverText()
        #expect(recovered.items.allSatisfy { $0.id != number.id })
        #expect(recovered.history(in: period, timeZone: zone).numbers.first?.average == 2)
        #expect(recovered.items.first { $0.id == legacy.id }?.text(on: today) == "Revised reflection")
    }

    @Test func duplicateNotesDoNotDuplicateTheStructuredReadingOrActivity() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DailyChecklistStore(storeURL: folder.appendingPathComponent("anchor.store"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z"))
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let today = DailyChecklist.dateKey(for: now, timeZone: zone)
        let first = try #require(store.add("Walk").items.last)
        let second = try #require(store.add("WALK").items.last)
        _ = try store.setChecked(true, itemID: first.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setChecked(true, itemID: second.id, on: today, now: { now }, timeZone: { zone })
        let withNote = try store.setNote("Taken after dinner", itemID: second.id, on: today, now: { now }, timeZone: { zone })
        let history = withNote.history(in: DateInterval(start: now, end: now), timeZone: zone)
        let day = try #require(history.days.first)
        #expect(day.entryCount == 1 && history.completions == 1)
        #expect(day.items.filter(\.isChecked).map(\.id) == [first.id])
        #expect(day.items.first { $0.id == second.id }?.text == "Taken after dinner")

        _ = try store.setChecked(false, itemID: first.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setChecked(false, itemID: second.id, on: today, now: { now }, timeZone: { zone })
        let notesOnly = try store.setNote("Taken before lunch", itemID: first.id, on: today, now: { now }, timeZone: { zone })
        let notesHistory = notesOnly.history(in: DateInterval(start: now, end: now), timeZone: zone)
        #expect(notesHistory.days.first?.entryCount == 2 && notesHistory.completions == 0)
    }

    @Test func privateRecoveryReportsPartialRepairAndKeepsTheInaccessibleSibling() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (unavailable, malformed) in [("entries.json", "notes.json"), ("notes.json", "entries.json")] {
            let url = folder.appendingPathComponent(UUID().uuidString)
            let store = DailyChecklistStore(storeURL: url)
            let item = try #require(store.add("Walk").items.first)
            let privateFolder = url.appendingPathExtension("daily-checklist-text")
            let unreadable = privateFolder.appendingPathComponent(unavailable)
            try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
            let broken = privateFolder.appendingPathComponent(malformed)
            let invalid = Data("{".utf8)
            try invalid.write(to: broken)
            #expect(try store.loadAvailable().textStorage == .unreadable)
            #expect(throws: DailyChecklistStore.EditError.privateRecoveryPartial) { try store.recoverText() }
            let remaining = try store.loadAvailable()
            #expect(remaining.textStorage == .unavailable)
            #expect(remaining.checklist.items.first?.id == item.id)
            let backups = try FileManager.default.contentsOfDirectory(at: privateFolder, includingPropertiesForKeys: nil)
            let backup = try #require(backups.first { $0.pathExtension == "unreadable" })
            #expect(try Data(contentsOf: backup) == invalid)
            #expect(try unreadable.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
            #expect(throws: DailyChecklistStore.EditError.privateRecoveryFailed) { try store.recoverText() }
        }
    }

    @Test func mondayWeekFollowsTheSelectedLocalDateAcrossTheWeekBoundary() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let formatter = ISO8601DateFormatter()
        let sunday = try #require(formatter.date(from: "2026-03-09T02:00:00Z"))
        let monday = try #require(formatter.date(from: "2026-03-09T15:00:00Z"))

        let keys: (Date) -> [String] = { day in
            DailyChecklist.mondayWeek(containing: day, timeZone: zone).map {
                DailyChecklist.dateKey(for: $0, timeZone: zone)
            }
        }
        #expect(keys(sunday) == (2...8).map { "2026-3-\($0)" })
        #expect(keys(monday) == (9...15).map { "2026-3-\($0)" })
    }

    @Test func weekResultUsesSevenLocalDaysEndingOnTheSelectedDay() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let selected = try #require(ISO8601DateFormatter().date(from: "2026-03-10T02:00:00Z"))
        let yesterday = selected.addingTimeInterval(-86_400)
        let data = """
            {"items":[
              {"id":"\(UUID())","title":"Stretch","checkedDates":["2026-3-2","2026-3-3","2026-3-9","2026-3-10"]},
              {"id":"\(UUID())","title":"Learn","checkedDates":[],"numbers":{"2026-3-2":8,"2026-3-3":2,"2026-3-9":0,"2026-3-10":20}},
              {"id":"\(UUID())","title":"Read","checkedDates":[],"numbers":{}}
            ]}
            """
        let items = try JSONDecoder().decode(DailyChecklist.self, from: Data(data.utf8)).items
        #expect(items[0].weekResult(ending: selected, timeZone: zone) == .checked(days: 2))
        #expect(items[1].weekResult(ending: selected, timeZone: zone) == .measured(average: 1, days: 2))
        #expect(items[1].weekResult(ending: yesterday, timeZone: zone) == .measured(average: 5, days: 2))
        #expect(items[2].weekResult(ending: selected, timeZone: zone) == .measured(average: nil, days: 0))
    }

    @Test func renamingKeepsIdentityAndReadingsWithoutMergingHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let store = DailyChecklistStore(storeURL: url)
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-29T12:00:00Z"))
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let today = "2026-11-29"
        let yesterday = "2026-11-28"
        let previous = try #require(store.add("Exericse").items.last)
        _ = try store.setChecked(true, itemID: previous.id, on: yesterday, now: { now }, timeZone: { zone })
        _ = try store.remove(previous.id)
        let checkbox = try #require(store.add("Exericse").items.last)
        let number = try #require(store.add("Reading houres", kind: .number).items.last)
        let archived = try #require(store.add("Walk").items.last)
        _ = try store.setChecked(true, itemID: checkbox.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setNumber(0, itemID: number.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.setChecked(true, itemID: archived.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.remove(archived.id)

        #expect(throws: DailyChecklistStore.EditError.emptyTitle) { try store.rename(checkbox.id, to: "  ") }
        #expect(throws: DailyChecklistStore.EditError.archivedTitleAlreadyUsed) { try store.rename(checkbox.id, to: " walk ") }
        #expect(throws: DailyChecklistStore.EditError.itemRemoved) { try store.rename(archived.id, to: "Run") }
        _ = try store.rename(checkbox.id, to: " exercise ")
        _ = try store.rename(checkbox.id, to: "Exercise")
        _ = try store.rename(number.id, to: "Reading hours")

        let reopened = try DailyChecklistStore(storeURL: url).load()
        #expect(reopened.items.map(\.id) == [checkbox.id, number.id])
        #expect(reopened.items.first?.isChecked(on: today) == true)
        #expect(reopened.items.last?.number(on: today) == 0)
        let history = reopened.history(in: DateInterval(start: now.addingTimeInterval(-86_400), end: now), timeZone: zone)
        #expect(history.days.first?.items.map(\.title) == ["Exercise", "Reading hours", "Walk"])
        #expect(history.days.last?.items.map(\.title) == ["Exercise"])
        #expect(history.itemTotals.first?.count == 2)
        #expect(history.numbers.first?.average == 0)
    }

    @Test func renamingOneDuplicateLeavesSharedHistoryWithTheOther() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DailyChecklistStore(storeURL: folder.appendingPathComponent("anchor.store"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-29T12:00:00Z"))
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let today = "2026-11-29"
        let original = try #require(store.add("Walk").items.last)
        _ = try store.setChecked(true, itemID: original.id, on: today, now: { now }, timeZone: { zone })
        _ = try store.remove(original.id)
        let first = try #require(store.add("Walk").items.last)
        _ = try store.add("Walk")
        _ = try store.add("Cycle")
        #expect(throws: DailyChecklistStore.EditError.titleAlreadyUsed) { try store.rename(first.id, to: "CYCLE") }
        let revised = try store.rename(first.id, to: "Run")
        let history = revised.history(in: DateInterval(start: now, end: now), timeZone: zone)
        #expect(revised.items.map(\.title) == ["Run", "Walk", "Cycle"])
        #expect(history.itemTotals.map(\.title) == ["Walk"])
    }

    @Test func recoveryPreservesUnreadableFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let file = url.appendingPathExtension("daily-checklist.json")
        let invalid = Data("{".utf8)
        try invalid.write(to: file)

        let store = DailyChecklistStore(storeURL: url)
        #expect(throws: DecodingError.self) { try store.add("Check the schedule") }
        #expect(try store.recover().items.isEmpty)
        #expect(try store.add("Check the schedule").items.count == 1)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let backup = try #require(files.first { $0.pathExtension == "unreadable" })
        #expect(try Data(contentsOf: backup) == invalid)
    }

    @Test func historyReadsLegacyFilesAndPreservesCompletionsWhenAnItemIsRemoved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let id = UUID()
        let oldFile = """
            {"items":[{"id":"\(id)","title":"Plan tomorrow","checkedDates":["2026-11-26","2026-11-27","2026-11-28"]}]}
            """
        try Data(oldFile.utf8).write(to: url.appendingPathExtension("daily-checklist.json"))
        let store = DailyChecklistStore(storeURL: url)
        let timeZone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        let formatter = ISO8601DateFormatter()
        let now = try #require(formatter.date(from: "2026-11-27T19:00:00+05:30"))
        let period = DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        let oldHistory = try store.load().history(in: period, timeZone: timeZone)
        #expect(oldHistory.completions == 2 && oldHistory.days.count == 2)
        #expect(oldHistory.itemTotals.first?.title == "Plan tomorrow")
        #expect(oldHistory.itemTotals.first?.count == 2)
        #expect(try store.remove(id).items.isEmpty)
        #expect(try store.load().history(in: period, timeZone: timeZone) == oldHistory)

        let added = try store.add("plan tomorrow")
        let replacement = try #require(added.items.first)
        let checked = try store.setChecked(true, itemID: replacement.id, on: "2026-11-27", now: { now }, timeZone: { timeZone })
        let combined = checked.history(in: period, timeZone: timeZone)
        #expect(combined.itemTotals.count == 1)
        #expect(combined.completions == 2)
        #expect(combined.itemTotals.first?.count == 2)
        #expect(combined.days.count == 2)
        #expect(combined.days.allSatisfy { $0.items.count == 1 })

        let withDuplicate = try store.add("PLAN TOMORROW")
        let duplicate = try #require(withDuplicate.items.last)
        let bothChecked = try store.setChecked(true, itemID: duplicate.id, on: "2026-11-27", now: { now }, timeZone: { timeZone })
        #expect(bothChecked.items.count == 2)
        #expect(bothChecked.history(in: period, timeZone: timeZone) == combined)
    }

    @Test func numbersKeepZeroSeparateFromBlankAndStayInTheirOwnHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let store = DailyChecklistStore(storeURL: url)
        let timeZone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-29T19:00:00+05:30"))
        let period = DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        let (today, yesterday) = ("2026-11-29", "2026-11-28")
        let check = try #require(store.add("Read").items.first)
        let number = try #require(store.add("Read", kind: .number).items.last)
        #expect(number.kind == .number && number.number(on: today) == nil)

        #expect(throws: DailyChecklistStore.EditError.wrongItemKind) {
            try store.setChecked(true, itemID: number.id, on: today, now: { now }, timeZone: { timeZone })
        }
        #expect(throws: DailyChecklistStore.EditError.dateClosed) {
            try store.setNumber(3, itemID: number.id, on: "2026-11-27", now: { now }, timeZone: { timeZone })
        }
        #expect(throws: DailyChecklistStore.EditError.invalidNumber) {
            try store.setNumber(.infinity, itemID: number.id, on: today, now: { now }, timeZone: { timeZone })
        }

        _ = try store.setChecked(true, itemID: check.id, on: today, now: { now }, timeZone: { timeZone })
        _ = try store.setNumber(0, itemID: number.id, on: today, now: { now }, timeZone: { timeZone })
        _ = try store.setNumber(2.5, itemID: number.id, on: yesterday, now: { now }, timeZone: { timeZone })
        let reopened = try DailyChecklistStore(storeURL: url).load()
        #expect(reopened.items.last?.number(on: today) == 0)
        let history = reopened.history(in: period, timeZone: timeZone)
        #expect(history.completions == 1 && history.daysWithChecks == 1)
        #expect(history.numbers.first?.count == 2 && history.numbers.first?.average == 1.25)
        #expect(history.days.first?.items.compactMap(\.number) == [0])
        _ = try store.setNumber(nil, itemID: number.id, on: today, now: { now }, timeZone: { timeZone })
        #expect(try store.load().items.last?.number(on: today) == nil)
        #expect(try store.remove(number.id).items.count == 1)
        let archived = try store.load().history(in: period, timeZone: timeZone)
        #expect(archived.numbers.first?.count == 1 && archived.numbers.first?.average == 2.5)
    }

    @Test func recurringItemsPersistAndOnlyTheLastTwoLocalDatesCanBeChecked() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let store = DailyChecklistStore(storeURL: url)
        let timeZone = try #require(TimeZone(identifier: "America/New_York"))
        // The clocks changed the day before. Local midnight here is 04:00 UTC.
        let formatter = ISO8601DateFormatter()
        let beforeMidnight = try #require(formatter.date(from: "2026-03-09T03:59:59Z"))
        let afterMidnight = beforeMidnight.addingTimeInterval(1)
        let (today, yesterday) = ("2026-3-8", "2026-3-7")
        #expect(DailyChecklist.availableDates(at: beforeMidnight, timeZone: timeZone) == [today, yesterday])
        #expect(try store.load().items.isEmpty)
        let added = try store.add("  Close open tabs  ")
        let item = try #require(added.items.first)
        #expect(item.title == "Close open tabs")
        let firstCheck = try store.setChecked(true, itemID: item.id, on: yesterday, now: { beforeMidnight }, timeZone: { timeZone })
        #expect(firstCheck.items.first?.isChecked(on: today) == false)
        #expect(firstCheck.items.first?.isChecked(on: yesterday) == true)
        let secondCheck = try store.setChecked(true, itemID: item.id, on: today, now: { beforeMidnight }, timeZone: { timeZone })
        #expect(try DailyChecklistStore(storeURL: url).load() == secondCheck)

        #expect(throws: DailyChecklistStore.EditError.dateClosed) {
            try store.setChecked(false, itemID: item.id, on: yesterday, now: { afterMidnight }, timeZone: { timeZone })
        }
        #expect(throws: DailyChecklistStore.EditError.dateClosed) {
            try store.setChecked(true, itemID: item.id, on: "2026-3-10", now: { afterMidnight }, timeZone: { timeZone })
        }
        #expect(try store.load() == secondCheck)
        let nextDay = try store.setChecked(true, itemID: item.id, on: "2026-3-9", now: { afterMidnight }, timeZone: { timeZone })
        #expect(nextDay.items.first?.isChecked(on: "2026-3-9") == true)
        #expect(nextDay.items.first?.isChecked(on: today) == true)
        #expect(nextDay.items.first?.isChecked(on: yesterday) == true)
        #expect(try store.remove(item.id).items.isEmpty)
    }
}
