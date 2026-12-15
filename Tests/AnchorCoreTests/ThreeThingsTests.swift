import Foundation
import SwiftData
import Testing

@testable import AnchorCore

@MainActor
struct ThreeThingsTests {
    @Test("Tomorrow’s priorities open on their own date, and yesterday keeps its completion")
    func datedPrioritiesSurviveReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchor-three-things-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Anchor.store")
        let monday = "2026-12-14"
        let tuesday = "2026-12-15"
        let wednesday = "2026-12-16"

        do {
            let store = ThreeThingsStore(container: try AnchorStore.makeContainer(kind: .localOnly, url: url))
            let days = try store.load(days: [monday, tuesday])
            let set = try store.saveTitles([0: "  Write the launch note  ", 1: "Take a walk"], from: #require(days[monday]))
            let first = try #require(set.things[0])
            let done = try store.setDone(true, slot: 0, expectedID: first.id, on: monday)
            #expect(done.completedCount == 1)
            let repeated = try store.setDone(true, slot: 0, expectedID: first.id, on: monday)
            #expect(repeated == done)
            _ = try store.saveTitles([2: "Read SwiftData docs"], from: #require(days[tuesday]))
        }

        let reopened = ThreeThingsStore(container: try AnchorStore.makeContainer(kind: .localOnly, url: url))
        let days = try reopened.load(days: [monday, tuesday, wednesday])
        #expect(days[monday]?.things[0]?.title == "Write the launch note")
        #expect(days[monday]?.things[0]?.isDone == true)
        #expect(days[monday]?.things[1]?.isDone == false)
        #expect(days[tuesday]?.things[2]?.title == "Read SwiftData docs")
        #expect(days[tuesday]?.completedCount == 0)
        #expect(days[wednesday]?.things.isEmpty == true)
    }

    @Test("Stale editors preserve other slots and can’t overwrite a changed priority")
    func independentEditsAndAtomicConflict() throws {
        let container = try AnchorStore.makeContainer(kind: .inMemory)
        let store = ThreeThingsStore(container: container)
        let day = "2026-12-15"
        let empty = try #require(store.load(days: [day])[day])
        let original = try store.saveTitles([0: "Draft launch", 1: "Pick up groceries"], from: empty)
        let firstEdit = try store.saveTitles([0: "Finish launch"], from: original)
        let secondEdit = try store.saveTitles([1: "Pick up the mail"], from: original)
        #expect(secondEdit.things[0]?.title == "Finish launch")
        #expect(secondEdit.things[1]?.title == "Pick up the mail")

        #expect(throws: ThreeThingsStore.EditError.self) {
            try store.saveTitles([0: "Must not be saved", 1: "Stale edit"], from: firstEdit)
        }
        #expect(try store.load(days: [day])[day] == secondEdit)
        let oldID = try #require(original.things[0]?.id)
        #expect(throws: ThreeThingsStore.EditError.self) {
            try store.setDone(true, slot: 0, expectedID: oldID, on: day)
        }
    }

    @Test("Clearing or replacing a slot doesn’t transfer its completed state")
    func replacingDonePriorityStartsOpen() throws {
        let store = ThreeThingsStore(container: try AnchorStore.makeContainer(kind: .inMemory))
        let day = "2026-12-15"
        let empty = try #require(store.load(days: [day])[day])
        let original = try store.saveTitles([0: "Read"], from: empty)
        let id = try #require(original.things[0]?.id)
        let done = try store.setDone(true, slot: 0, expectedID: id, on: day)
        let cleared = try store.saveTitles([0: "  "], from: done)
        #expect(cleared.things.isEmpty)
        let replaced = try store.saveTitles([0: "Walk"], from: cleared)
        #expect(replaced.things[0]?.isDone == false)
        #expect(replaced.things[0]?.id != id)
    }
}
