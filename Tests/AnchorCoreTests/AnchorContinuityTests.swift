import CoreData
import Foundation
import SwiftData
import Testing
@testable import AnchorCore

@MainActor
struct AnchorContinuityTests {
    @Test func migratesExistingRecordsAndKeepsDeletesAcrossReopen() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-03T12:00:00Z"))
        let day = DailyChecklist.dateKey(for: now)
        let local = DailyChecklistStore(storeURL: url)
        let check = try #require(local.add("Walk").items.first)
        let reading = try #require(local.add("Hours", kind: .number).items.last)
        _ = try local.setChecked(true, itemID: check.id, on: day, now: { now })
        _ = try local.setNumber(0, itemID: reading.id, on: day, now: { now })
        _ = try local.setNote("After lunch", itemID: check.id, on: day, now: { now })

        let ledger = DayLedgerStore(storeURL: url)
        let actual = DayLedgerEntry(title: "Walked", start: now, end: now.addingTimeInterval(900), notes: "Outside")
        try ledger.save(actual, replacing: nil)
        let checkIns = PlannerCheckInStore(storeURL: url)
        let checkIn = PlannerCheckIn(id: UUID(), title: "Review", plannedStart: now, outcome: .blocked, reason: "Waiting for feedback")
        try checkIns.save(checkIn)

        let container = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let synced = DailyChecklistStore(storeURL: url, container: container)
        let loaded = try synced.load()
        #expect(loaded.items.map(\.id) == [check.id, reading.id])
        #expect(loaded.items.first?.isChecked(on: day) == true)
        #expect(loaded.items.last?.number(on: day) == 0)
        #expect(loaded.note(on: day, for: check) == "After lunch")

        let syncedLedger = DayLedgerStore(storeURL: url, container: container)
        #expect(try syncedLedger.load().entries == [actual])
        let syncedCheckIns = PlannerCheckInStore(storeURL: url, container: container)
        #expect(try syncedCheckIns.load().records[checkIn.id] == checkIn)
        _ = try synced.setNote(nil, itemID: check.id, on: day, now: { now })
        _ = try synced.setChecked(false, itemID: check.id, on: day, now: { now })
        _ = try synced.remove(check.id)
        try syncedLedger.remove(actual)

        let reopened = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let restored = try DailyChecklistStore(storeURL: url, container: reopened).load()
        #expect(restored.items.map(\.id) == [reading.id])
        #expect(restored.note(on: day, for: check) == nil)
        #expect(try DayLedgerStore(storeURL: url, container: reopened).load().entries.isEmpty)
        #expect(try local.load().items.first?.isChecked(on: day) == true)
        #expect(try ledger.load().entries == [actual])
    }

    @Test func independentChecklistEditsConvergeWithDuplicateDelivery() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let firstURL = folder.appendingPathComponent("mac.store")
        let secondURL = folder.appendingPathComponent("phone.store")
        let first = try AnchorStore.makeContainer(kind: .localOnly, url: firstURL)
        let second = try AnchorStore.makeContainer(kind: .localOnly, url: secondURL)
        let mac = DailyChecklistStore(storeURL: firstURL, container: first)
        let phone = DailyChecklistStore(storeURL: secondURL, container: second)
        let item = try #require(mac.add("Learning hours", kind: .number).items.first)
        try replicate(from: first, to: second)

        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-03T12:00:00Z"))
        let day = DailyChecklist.dateKey(for: now)
        let yesterday = try #require(DailyChecklist.availableDates(at: now).last)
        _ = try mac.setNumber(1.5, itemID: item.id, on: day, now: { now })
        _ = try phone.setNumber(0, itemID: item.id, on: yesterday, now: { now })
        _ = try phone.setNote("Travel day", itemID: item.id, on: day, now: { now })
        _ = try phone.rename(item.id, to: "Study hours")

        try replicate(from: first, to: second)
        try replicate(from: second, to: first)
        try replicate(from: first, to: second)
        for result in [try mac.load(), try phone.load()] {
            let updated = try #require(result.items.first)
            #expect(result.items.count == 1 && updated.title == "Study hours")
            #expect(updated.number(on: day) == 1.5 && updated.number(on: yesterday) == 0)
            #expect(result.note(on: day, for: updated) == "Travel day")
        }

        _ = try mac.setNumber(2, itemID: item.id, on: day, now: { now })
        _ = try phone.setNumber(3, itemID: item.id, on: day, now: { now })
        try replicate(from: second, to: first)
        try replicate(from: first, to: second)
        let macValue = try mac.load().items.first?.number(on: day)
        let phoneValue = try phone.load().items.first?.number(on: day)
        #expect(macValue == phoneValue)
        #expect(macValue == 2 || macValue == 3)
    }

    @Test func migratedDistractionCanBeReadFromAnEncryptedModelFieldWithoutLegacyFiles() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let firstURL = folder.appendingPathComponent("mac.store")
        let secondURL = folder.appendingPathComponent("phone.store")
        let first = ModelContext(try AnchorStore.makeContainer(kind: .localOnly, url: firstURL))
        let id = UUID()
        let vault = LocalDistractionNotes(storeURL: firstURL)
        try vault.write(.init(current: .init(note: "Synthetic interruption", keywords: ["call"])), id: id)
        let item = Distraction(id: id, note: "")
        item.privateDraft = nil
        first.insert(item)
        try AnchorStore.save(first)
        let payload = try #require(item.continuityContent)
        #expect(item.note.isEmpty && item.keywords.isEmpty)

        let second = ModelContext(try AnchorStore.makeContainer(kind: .localOnly, url: secondURL))
        let received = Distraction(id: id, note: "")
        received.privateDraft = nil
        received.continuityContent = payload
        second.insert(received)
        try second.save()
        #expect(try LocalDistractionNotes(storeURL: secondURL).read(id) == nil)
        #expect(received.privateNote == "Synthetic interruption")
        #expect(received.privateKeywords == ["call"])
    }

    @Test func checkInRejectsAStaleDraft() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let container = try AnchorStore.makeContainer(kind: .localOnly, url: url)
        let store = PlannerCheckInStore(storeURL: url, container: container)
        let initial = PlannerCheckIn(id: UUID(), title: "Review", plannedStart: Date(), outcome: .successful, reason: "")
        try store.save(initial, replacing: nil)
        var remote = initial
        remote.outcome = .blocked
        remote.reason = "Waiting for review"
        try store.save(remote, replacing: initial)
        var stale = initial
        stale.outcome = .unsuccessful
        #expect(throws: PlannerCheckInStore.ValidationError.changedElsewhere) {
            try store.save(stale, replacing: initial)
        }
        #expect(try store.load().records[initial.id] == remote)
    }

    @Test func deletedActualDoesNotReturnAfterAnOfflineEdit() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let firstURL = folder.appendingPathComponent("mac.store")
        let secondURL = folder.appendingPathComponent("phone.store")
        let first = try AnchorStore.makeContainer(kind: .localOnly, url: firstURL)
        let second = try AnchorStore.makeContainer(kind: .localOnly, url: secondURL)
        let mac = DayLedgerStore(storeURL: firstURL, container: first)
        let phone = DayLedgerStore(storeURL: secondURL, container: second)
        let start = Date()
        let entry = DayLedgerEntry(title: "Walk", start: start, end: start.addingTimeInterval(900))
        try mac.save(entry, replacing: nil)
        try replicate(from: first, to: second)
        var updated = entry
        updated.notes = "Edit made offline"
        try phone.save(updated, replacing: entry)
        try mac.remove(entry)
        var stillOffline = updated
        stillOffline.notes = "Another edit before seeing the deletion"
        try phone.save(stillOffline, replacing: updated)
        try replicate(from: second, to: first)
        try replicate(from: first, to: second)
        #expect(try mac.load().entries.isEmpty)
        #expect(try phone.load().entries.isEmpty)
        let rows = try ModelContext(first).fetch(FetchDescriptor<AnchorContinuityRecord>())
        #expect(!rows.isEmpty && rows.allSatisfy { $0.payload == nil })
        try phone.save(entry, replacing: nil)
        try replicate(from: second, to: first)
        #expect(try mac.load().entries == [entry])
    }

    @Test func keepsBothLegacyActualVersionsWhenTwoDevicesHaveTheSameSlot() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let firstURL = folder.appendingPathComponent("mac.store")
        let secondURL = folder.appendingPathComponent("phone.store")
        let first = try AnchorStore.makeContainer(kind: .localOnly, url: firstURL)
        let second = try AnchorStore.makeContainer(kind: .localOnly, url: secondURL)
        let start = Date()
        let macEntry = DayLedgerEntry(title: "Walk", start: start, end: start.addingTimeInterval(900))
        var phoneEntry = macEntry
        phoneEntry.notes = "Logged on the phone"
        try DayLedgerStore(storeURL: firstURL).save(macEntry, replacing: nil)
        try DayLedgerStore(storeURL: secondURL).save(phoneEntry, replacing: nil)

        let mac = DayLedgerStore(storeURL: firstURL, container: first)
        let phone = DayLedgerStore(storeURL: secondURL, container: second)
        _ = try mac.load()
        try replicate(from: first, to: second)
        _ = try phone.load()
        try replicate(from: second, to: first)
        let macView = try mac.load()
        let phoneView = try phone.load()
        #expect(macView.entries == phoneView.entries)
        #expect(macView.legacyAlternates == phoneView.legacyAlternates)
        #expect(macView.entries.count == 1 && macView.legacyAlternates.count == 1)
        #expect(Set((macView.entries + macView.legacyAlternates).map(\.notes)) == ["", "Logged on the phone"])
        let current = try #require(macView.entries.first)
        var edited = current
        edited.notes = "Edited after migration"
        try mac.save(edited, replacing: current)
        #expect(try mac.load().legacyAlternates.count == 2)
    }

    @Test func privateLogNotesMigrateAndStayOutOfHubPayloads() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("anchor.store")
        let context = ModelContext(try AnchorStore.makeContainer(kind: .localOnly, url: url))
        let log = PlanBlock(title: "Recorded", details: "Private actual note", plannedStart: Date(), plannedSeconds: 900)
        log.isUnplannedTimeLog = true
        context.insert(log)
        try context.save()

        #expect(PlanBlockPayload(log).details.isEmpty)
        try AnchorStore.migratePrivateNotes(in: context)
        #expect(log.details.isEmpty && log.recordedNotes == "Private actual note")
        #expect(PlanBlockPayload(log).details.isEmpty)
        let actual = DayLedgerEntry(title: log.title, start: log.plannedStart, end: log.plannedEnd, notes: log.recordedNotes)
        #expect(PlanBlockPayload(actual.scheduledCopy(startingAt: actual.start)).details.isEmpty)
        log.details = "Late edit from an older app"
        try context.save()
        try AnchorStore.migratePrivateNotes(in: context)
        #expect(log.recordedNotes == "Private actual note")
        #expect(log.retainedRecordedNotes == ["Late edit from an older app"])
        #expect(log.details.isEmpty)
        log.recordedNotes = ""
        try context.save()
        #expect(log.recordedNotes.isEmpty)
        log.details = "Another old app edit after clearing"
        try context.save()
        try AnchorStore.migratePrivateNotes(in: context)
        #expect(log.recordedNotes.isEmpty)
        #expect(log.retainedRecordedNotes == ["Late edit from an older app", "Another old app edit after clearing"])
        let plan = PlanBlock(title: "Planned", details: "Shared plan context", plannedStart: Date(), plannedSeconds: 900)
        #expect(PlanBlockPayload(plan).details == "Shared plan context")
    }

    @Test func privatePayloadsUseEncryptedCloudKitAttributes() throws {
        let model = try #require(NSManagedObjectModel.makeManagedObjectModel(for: AnchorStore.schema))
        let planner = try #require(model.entitiesByName["AnchorContinuityRecord"]?.attributesByName["payload"])
        let note = try #require(model.entitiesByName["Distraction"]?.attributesByName["continuityContent"])
        #expect(planner.allowsCloudEncryption)
        let log = try #require(model.entitiesByName["PlanBlock"]?.attributesByName["loggedTimeNotes"])
        #expect(note.allowsCloudEncryption)
        #expect(log.allowsCloudEncryption)
    }

    @Test func legacyPreferenceImportFillsMissingFieldsWithoutOverwritingAChoice() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        try PlannerContinuityPreferences.set(15, for: .timetableGridMinutes, in: container)
        try PlannerContinuityPreferences.importLegacy(
            [.timetableHourHeight: 84, .timetableGridMinutes: 5, .plannerReminderLeadMinutes: -1], into: container
        )
        let records = try ModelContext(container).fetch(PlannerContinuityPreferences.descriptor)
        #expect(PlannerContinuityPreferences.value(.timetableGridMinutes, in: records) == 15)
        #expect(PlannerContinuityPreferences.value(.timetableHourHeight, in: records) == 84)
        #expect(PlannerContinuityPreferences.value(.plannerReminderLeadMinutes, in: records) == -1)
    }

    /// Mimic arriving CloudKit rows with another local container. This exercises
    /// merge and storage behavior without signing into a real iCloud account.
    private func replicate(from source: ModelContainer, to destination: ModelContainer) throws {
        let copies = try ModelContext(source).fetch(FetchDescriptor<AnchorContinuityRecord>())
        let target = ModelContext(destination)
        for copy in copies {
            target.insert(AnchorContinuityRecord(
                id: copy.id, domain: copy.domain, key: copy.key, generation: copy.generation, revision: copy.revision, payload: copy.payload
            ))
        }
        try target.save()
    }

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
