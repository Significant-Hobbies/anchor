import Foundation
import SwiftData

public struct DailyChecklist: Codable, Equatable {
    public struct Item: Codable, Identifiable, Equatable {
        public let id: UUID
        public fileprivate(set) var title: String
        fileprivate var checkedDates: Set<String> = []
        // Legacy checkboxes decode without either of these keys.
        fileprivate var numbers: [String: Double]?
        fileprivate var texts: [String: String]?

        public enum Kind: String, Codable, CaseIterable, Identifiable {
            case checkbox, number, text
            public var id: Self { self }
        }

        public var kind: Kind {
            if texts != nil { return .text }
            if numbers != nil { return .number }
            return .checkbox
        }

        public func number(on date: String) -> Double? {
            numbers?[date]
        }

        public func text(on date: String) -> String? {
            texts?[date]
        }

        public func isChecked(on date: String) -> Bool {
            checkedDates.contains(date)
        }

        public func isLogged(on date: String) -> Bool {
            switch kind {
            case .checkbox: isChecked(on: date)
            case .number: number(on: date) != nil
            case .text: isChecked(on: date) || text(on: date) != nil
            }
        }

        fileprivate var loggedDates: Set<String> {
            if let texts { return checkedDates.union(texts.keys) }
            if let numbers { return Set(numbers.keys) }
            return checkedDates
        }

        public enum WeekResult: Equatable {
            case checked(days: Int)
            case measured(average: Double?, days: Int)
            case written(days: Int)
        }

        public func weekResult(ending day: Date, timeZone: TimeZone = .current) -> WeekResult {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let end = calendar.startOfDay(for: day)
            let keys = (0..<7).compactMap { offset in
                calendar.date(byAdding: .day, value: -offset, to: end)
                    .map { DailyChecklist.dateKey(for: $0, timeZone: timeZone) }
            }
            if let texts {
                return .written(days: keys.count { texts[$0] != nil })
            }
            if let numbers {
                let values = keys.compactMap { numbers[$0] }
                return .measured(average: DailyChecklist.mean(values), days: values.count)
            }
            return .checked(days: keys.count(where: checkedDates.contains))
        }
    }

    public fileprivate(set) var items: [Item] = []
    // Optional for files saved before checklist history was introduced.
    fileprivate var archivedItems: [Item]?
    // Notes are encoded separately, in the private checklist directory.
    fileprivate var notes: [UUID: [String: String]]? = nil

    private enum CodingKeys: String, CodingKey {
        case items, archivedItems
    }

    public func note(on date: String, for item: Item) -> String? {
        item.text(on: date) ?? notes?[item.id]?[date]
    }

    public struct History: Equatable {
        public struct Day: Equatable, Identifiable {
            public let date: Date
            public let items: [Reading]
            public var id: Date { date }

            public var entryCount: Int { items.count(where: \.countsAsActivity) }
        }

        public struct Reading: Equatable, Identifiable {
            public let id: UUID
            public let title: String
            public let number: Double?
            public let text: String?
            public let kind: Item.Kind
            public let isChecked: Bool
            fileprivate let countsAsActivity: Bool
        }

        public struct ItemTotal: Equatable, Identifiable {
            public let title: String
            public let count: Int
            public var id: String { title.lowercased() }
        }

        public struct NumberSummary: Equatable, Identifiable {
            public let title: String
            public let count: Int
            public let average: Double
            public var id: String { title.lowercased() }
        }

        public let days: [Day]
        public let itemTotals: [ItemTotal]
        public let numbers: [NumberSummary]
        public var completions: Int { itemTotals.reduce(0) { $0 + $1.count } }
        public var daysWithChecks: Int { days.count(where: { day in day.items.contains { $0.isChecked } }) }
    }

    public func history(in period: DateInterval, timeZone: TimeZone = .current) -> History {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: period.start)
        let end = calendar.startOfDay(for: period.end)
        struct Key: Hashable {
            let title: String
            let kind: Item.Kind
            let noteItemID: UUID?
        }
        var itemsByDay: [Date: [Key: History.Reading]] = [:]
        for item in items + (archivedItems ?? []) {
            let dates = item.loggedDates.union(notes?[item.id]?.keys ?? [:].keys)
            let title = item.title.lowercased()
            for key in dates {
                guard let date = Self.date(forKey: key, calendar: calendar), date >= start, date <= end else { continue }
                let note = note(on: key, for: item)
                let checked = item.isChecked(on: key)
                let number = item.number(on: key)
                let primaryKey = Key(title: title, kind: checked ? .checkbox : item.kind, noteItemID: nil)
                if checked || number != nil, itemsByDay[date]?[primaryKey] == nil {
                    itemsByDay[date, default: [:]][primaryKey] = .init(
                        id: item.id, title: item.title, number: number, text: note, kind: item.kind,
                        isChecked: checked, countsAsActivity: true
                    )
                } else if let note {
                    let noteKey = Key(title: title, kind: item.kind, noteItemID: item.id)
                    itemsByDay[date, default: [:]][noteKey] = .init(
                        id: item.id, title: item.title, number: nil, text: note, kind: item.kind,
                        isChecked: false, countsAsActivity: !checked && number == nil
                    )
                }
            }
        }

        let days = itemsByDay.map { date, readings in
            History.Day(date: date, items: readings.values.sorted {
                let left = $0.title.lowercased()
                let right = $1.title.lowercased()
                if left != right { return left < right }
                if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
                return $0.id.uuidString < $1.id.uuidString
            })
        }.sorted { $0.date > $1.date }
        let readings = days.flatMap { day in
            (itemsByDay[day.date] ?? [:]).compactMap { key, reading in
                key.noteItemID == nil ? reading : nil
            }
        }
        let checks = Dictionary(grouping: readings.filter(\.isChecked), by: { $0.title.lowercased() })
        let itemTotals = checks.values.compactMap { days -> History.ItemTotal? in
            guard let item = days.first else { return nil }
            return .init(title: item.title, count: days.count)
        }.sorted {
            $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count
        }
        let measurements = Dictionary(grouping: readings.filter { $0.number != nil }, by: { $0.title.lowercased() })
        let numbers = measurements.values.compactMap { readings -> History.NumberSummary? in
            guard let first = readings.first else { return nil }
            let values = readings.compactMap(\.number)
            guard let average = Self.mean(values) else { return nil }
            return .init(title: first.title, count: values.count, average: average)
        }.sorted { $0.id < $1.id }
        return History(days: days, itemTotals: itemTotals, numbers: numbers)
    }

    private static func mean(_ values: [Double]) -> Double? {
        guard let magnitude = values.map(abs).max() else { return nil }
        guard magnitude > 0 else { return 0 }
        return (values.reduce(0) { $0 + $1 / magnitude } / Double(values.count)) * magnitude
    }

    public static func dateKey(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)"
    }

    static func date(forKey key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              dateKey(for: date, timeZone: calendar.timeZone) == key else { return nil }
        return date
    }

    public static func availableDates(at now: Date, timeZone: TimeZone = .current) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = dateKey(for: now, timeZone: timeZone)
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        else { return [today] }
        return [today, dateKey(for: yesterday, timeZone: timeZone)]
    }

    public static func mondayWeek(containing day: Date, timeZone: TimeZone = .current) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        guard let monday = calendar.dateInterval(of: .weekOfYear, for: day)?.start else { return [] }
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: monday) }
    }
}

public struct DailyChecklistStore {
    private let url: URL
    private let textDirectory: URL
    private let continuity: AnchorContinuityRecords?
    private var textURL: URL { textDirectory.appendingPathComponent("entries.json") }
    private var notesURL: URL { textDirectory.appendingPathComponent("notes.json") }

    public init(storeURL: URL, container: ModelContainer? = nil) {
        url = storeURL.appendingPathExtension("daily-checklist.json")
        textDirectory = storeURL.appendingPathExtension("daily-checklist-text")
        continuity = container.map(AnchorContinuityRecords.init(container:))
    }

    public func load() throws -> DailyChecklist {
        if continuity != nil {
            let result = try loadAvailable()
            guard result.textStorage == .available else { throw CocoaError(.fileReadCorruptFile) }
            return result.checklist
        }
        return try combined(
            load(from: url, default: DailyChecklist()),
            load(from: textURL, default: DailyChecklist()),
            load(from: notesURL, default: [:])
        )
    }

    public enum TextStorageStatus: Equatable {
        case available, unreadable, unreadableEntries, unavailable
    }

    public func loadAvailable() throws -> (checklist: DailyChecklist, textStorage: TextStorageStatus) {
        guard let continuity else { return try loadLegacyAvailable() }
        let legacy = availableLegacyForSync()
        let checklist = try continuity.transaction(in: .checklist) { transaction in
            transaction.importLegacy(try Self.syncPayloads(for: legacy.checklist))
            return try Self.checklist(from: transaction.payloads)
        }
        return (checklist, legacy.textStorage)
    }

    private func availableLegacyForSync() -> (checklist: DailyChecklist, textStorage: TextStorageStatus) {
        loadLegacyText(for: { try load(from: url, default: DailyChecklist()) })
    }

    private func loadLegacyAvailable() throws -> (checklist: DailyChecklist, textStorage: TextStorageStatus) {
        let structured = try load(from: url, default: DailyChecklist())
        return loadLegacyText(for: { structured })
    }

    private func loadLegacyText(for structuredItems: () throws -> DailyChecklist)
        -> (checklist: DailyChecklist, textStorage: TextStorageStatus) {
        var status = TextStorageStatus.available
        func loadPrivate<Value: Decodable>(from file: URL, default empty: Value) -> Value {
            do {
                return try load(from: file, default: empty)
            } catch is DecodingError {
                if status != .unreadableEntries { status = .unreadable }
            } catch {
                if status == .available { status = .unavailable }
            }
            return empty
        }
        let structured: DailyChecklist
        do { structured = try structuredItems() }
        catch is DecodingError {
            status = .unreadableEntries
            structured = DailyChecklist()
        } catch {
            status = .unavailable
            structured = DailyChecklist()
        }
        let text = loadPrivate(from: textURL, default: DailyChecklist())
        let notes = loadPrivate(from: notesURL, default: [UUID: [String: String]]())
        return (combined(structured, text, notes), status)
    }

    public func add(_ title: String, kind: DailyChecklist.Item.Kind = .checkbox) throws -> DailyChecklist {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return try load() }
        return try update(allowUnavailableText: kind != .text) {
            Self.appendItem(id: UUID(), title: title, kind: kind, to: &$0)
        }
    }

    private static func appendItem(id: UUID, title: String, kind: DailyChecklist.Item.Kind, to checklist: inout DailyChecklist) {
        checklist.items.append(.init(id: id, title: title, numbers: kind == .number ? [:] : nil, texts: kind == .text ? [:] : nil))
    }

    public func remove(_ id: UUID, preserveStructuredIdentity: Bool = false) throws -> DailyChecklist {
        try update(structuredItem: id, requiresNotes: { $0.loggedDates.isEmpty }) {
            Self.removeItem(id, from: &$0, preserveStructuredIdentity: preserveStructuredIdentity)
        }
    }

    private static func removeItem(_ id: UUID, from checklist: inout DailyChecklist, preserveStructuredIdentity: Bool = false) {
        guard let index = checklist.items.firstIndex(where: { $0.id == id }) else { return }
        let item = checklist.items.remove(at: index)
        if !item.loggedDates.isEmpty || checklist.notes?[id]?.isEmpty == false || (preserveStructuredIdentity && item.kind != .text) {
            checklist.archivedItems = (checklist.archivedItems ?? []) + [item]
        }
    }

    public func rename(_ id: UUID, to title: String) throws -> DailyChecklist {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw EditError.emptyTitle }
        return try update(structuredItem: id) {
            try Self.renameItem(id, to: title, in: &$0)
        }
    }

    private static func renameItem(_ id: UUID, to title: String, in checklist: inout DailyChecklist) throws {
        guard let index = checklist.items.firstIndex(where: { $0.id == id }) else { throw EditError.itemRemoved }
        let item = checklist.items[index]
        if item.kind == .text {
            checklist.items[index].title = title
            return
        }
        let key = title.lowercased()
        let oldKey = item.title.lowercased()
        func matches(_ candidate: DailyChecklist.Item, key: String) -> Bool {
            candidate.kind == item.kind && candidate.title.lowercased() == key
        }
        if key != oldKey {
            guard !checklist.items.contains(where: { matches($0, key: key) }) else { throw EditError.titleAlreadyUsed }
            guard checklist.archivedItems?.contains(where: { matches($0, key: key) }) != true else {
                throw EditError.archivedTitleAlreadyUsed
            }
        }
        checklist.items[index].title = title
        let anotherItemKeepsOldName = checklist.items.contains {
            $0.id != id && matches($0, key: oldKey)
        }
        if !anotherItemKeepsOldName, var archive = checklist.archivedItems {
            for index in archive.indices where matches(archive[index], key: oldKey) { archive[index].title = title }
            checklist.archivedItems = archive
        }
    }

    public enum EditError: Error {
        case dateClosed
        case itemRemoved
        case wrongItemKind
        case invalidNumber
        case emptyTitle
        case titleAlreadyUsed
        case archivedTitleAlreadyUsed
        case privateRecoveryFailed
        case privateRecoveryPartial
    }

    public func setChecked(_ checked: Bool, itemID: UUID, on day: String,
                           now: () -> Date = Date.init, timeZone: () -> TimeZone = { .current }) throws -> DailyChecklist {
        try update(structuredItem: itemID) { checklist in
            let index = try self.itemIndex(itemID, in: checklist, on: day, now: now, timeZone: timeZone)
            guard checklist.items[index].kind != .number else { throw EditError.wrongItemKind }
            Self.setCheckValue(checked, on: day, item: &checklist.items[index])
        }
    }

    private static func setCheckValue(_ checked: Bool, on day: String, item: inout DailyChecklist.Item) {
        if checked { item.checkedDates.insert(day) } else { item.checkedDates.remove(day) }
    }

    public func setNumber(_ value: Double?, itemID: UUID, on day: String,
                          now: () -> Date = Date.init, timeZone: () -> TimeZone = { .current }) throws -> DailyChecklist {
        if value?.isFinite == false { throw EditError.invalidNumber }
        return try editItem(itemID, kind: .number, on: day, now: now, timeZone: timeZone) { item in
            item.numbers?[day] = value
        }
    }

    public func setText(_ value: String?, itemID: UUID, on day: String,
                        now: () -> Date = Date.init, timeZone: () -> TimeZone = { .current }) throws -> DailyChecklist {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try editItem(itemID, kind: .text, on: day, now: now, timeZone: timeZone) { item in
            item.texts?[day] = text.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    public func setNote(_ value: String?, itemID: UUID, on day: String,
                        now: () -> Date = Date.init, timeZone: () -> TimeZone = { .current }) throws -> DailyChecklist {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = text.flatMap { $0.isEmpty ? nil : $0 }
        return try update(structuredItem: itemID, requiresNotes: { _ in true }) { checklist in
            let index = try self.itemIndex(itemID, in: checklist, on: day, now: now, timeZone: timeZone)
            if checklist.items[index].kind == .text {
                checklist.items[index].texts?[day] = note
            } else {
                var notes = checklist.notes ?? [:]
                var dates = notes[itemID] ?? [:]
                dates[day] = note
                notes[itemID] = dates.isEmpty ? nil : dates
                checklist.notes = notes
            }
        }
    }

    private func editItem(_ id: UUID, kind: DailyChecklist.Item.Kind, on day: String, now: () -> Date,
                          timeZone: () -> TimeZone, edit: (inout DailyChecklist.Item) -> Void) throws -> DailyChecklist {
        try update(allowUnavailableText: kind != .text) { checklist in
            let index = try self.itemIndex(id, in: checklist, on: day, now: now, timeZone: timeZone)
            guard checklist.items[index].kind == kind else { throw EditError.wrongItemKind }
            edit(&checklist.items[index])
        }
    }

    private func itemIndex(_ id: UUID, in checklist: DailyChecklist, on day: String,
                           now: () -> Date, timeZone: () -> TimeZone) throws -> Int {
        guard DailyChecklist.availableDates(at: now(), timeZone: timeZone()).contains(day)
        else { throw EditError.dateClosed }
        guard let index = checklist.items.firstIndex(where: { $0.id == id })
        else { throw EditError.itemRemoved }
        return index
    }

    #if !os(watchOS)
    /// Project only structured checklist metadata and this day's checkbox and
    /// numeric readings. Note-only history and text entries are not exposed.
    @MainActor func agentRead(day: String) throws -> [String: Any] {
        guard let continuity else { throw AnchorCommandError.protected }
        _ = try load(from: url, default: DailyChecklist())
        let legacy = availableLegacyForSync()
        return try continuity.inspect(in: .checklist) { transaction in
            transaction.importLegacy(try Self.syncPayloads(for: legacy.checklist))
            let checklist = try Self.checklist(from: transaction.payloads)
            var snapshot = Self.agentSnapshot(checklist, day: day)
            snapshot["version"] = try AnchorNativeRecords.version(snapshot)
            return snapshot
        }
    }

    @MainActor func applyAgent(_ command: AnchorDeviceCommand, day: String, now: Date,
                               timeZone: TimeZone) throws -> [UUID] {
        guard continuity != nil, let id = command.args.itemID else { throw AnchorCommandError.protected }
        let args = command.args
        let adding = command.action == .addChecklistItem
        let removal = command.action == .removeChecklistItem
        var changed = false
        do {
            _ = try update(allowUnavailableText: adding || command.action == .setChecklistNumber,
                structuredItem: adding ? nil : id,
                requiresNotes: { removal && $0.loggedDates.isEmpty }, reservedNewItemID: adding ? id : nil,
                requireReadableStructuredLegacy: true) { checklist in
                let snapshot = Self.agentSnapshot(checklist, day: day)
                guard try AnchorNativeRecords.version(snapshot) == args.expectedVersion else { throw AnchorCommandError.stale }
                let previous = checklist
                if adding {
                    Self.appendItem(id: id, title: args.title!.trimmingCharacters(in: .whitespacesAndNewlines),
                                    kind: args.checklistKind!, to: &checklist)
                } else {
                    guard let item = checklist.items.first(where: { $0.id == id }) else { throw AnchorCommandError.reference }
                    guard item.kind != .text else { throw AnchorCommandError.protected }
                    switch command.action {
                    case .renameChecklistItem:
                        try Self.renameItem(id, to: args.title!.trimmingCharacters(in: .whitespacesAndNewlines), in: &checklist)
                    case .removeChecklistItem:
                        Self.removeItem(id, from: &checklist)
                    case .setChecklistChecked, .setChecklistNumber:
                        let index = try itemIndex(id, in: checklist, on: day, now: { now }, timeZone: { timeZone })
                        if command.action == .setChecklistChecked {
                            guard item.kind == .checkbox else { throw AnchorCommandError.protected }
                            Self.setCheckValue(args.checked!, on: day, item: &checklist.items[index])
                        } else {
                            guard item.kind == .number else { throw AnchorCommandError.protected }
                            checklist.items[index].numbers?[day] = args.number
                        }
                    default:
                        throw AnchorCommandError.invalidArguments
                    }
                }
                changed = previous != checklist
            }
        } catch EditError.dateClosed {
            throw AnchorCommandError.protected
        } catch EditError.titleAlreadyUsed, EditError.archivedTitleAlreadyUsed {
            throw AnchorCommandError.protected
        } catch EditError.itemRemoved {
            throw AnchorCommandError.reference
        }
        return changed ? [id] : []
    }

    private static func agentSnapshot(_ checklist: DailyChecklist, day: String) -> [String: Any] {
        func row(_ item: DailyChecklist.Item, archived: Bool) -> [String: Any] {
            ["id": item.id.uuidString, "title": item.title, "kind": item.kind.rawValue, "isArchived": archived,
             "checked": item.kind == .checkbox ? item.isChecked(on: day) as Any : NSNull(),
             "number": item.number(on: day) as Any? ?? NSNull()]
        }
        let active = checklist.items.filter { $0.kind != .text }.map { row($0, archived: false) }
        let archived = (checklist.archivedItems ?? []).filter {
            $0.kind != .text && $0.isLogged(on: day)
        }.map { row($0, archived: true) }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        let canonical = parts.count == 3 ? String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2]) : day
        return ["day": canonical, "items": active + archived]
    }
    #endif

    public func recover() throws -> DailyChecklist {
        let repaired = try update(recoverUnreadable: true) { _ in }
        return continuity == nil ? repaired : try loadAvailable().checklist
    }

    public func recoverText() throws -> DailyChecklist {
        let repaired = try update(recoverUnreadableText: true) { _ in }
        return continuity == nil ? repaired : try loadAvailable().checklist
    }

    private func load<Value: Decodable>(from file: URL, default empty: Value) throws -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return empty
        }
    }

    private func combined(_ structured: DailyChecklist, _ text: DailyChecklist,
                          _ notes: [UUID: [String: String]]) -> DailyChecklist {
        var checklist = structured
        checklist.notes = notes.isEmpty ? nil : notes
        checklist.items.append(contentsOf: text.items)
        if let archive = text.archivedItems {
            checklist.archivedItems = (checklist.archivedItems ?? []) + archive
        }
        return checklist
    }

    private func partition(_ checklist: DailyChecklist, text: Bool) -> DailyChecklist {
        var part = DailyChecklist()
        part.items = checklist.items.filter { ($0.kind == .text) == text }
        let archive = checklist.archivedItems?.filter { ($0.kind == .text) == text }
        part.archivedItems = archive?.isEmpty == false ? archive : nil
        return part
    }

    private func prepareTextDirectory() throws {
        try FileManager.default.createDirectory(at: textDirectory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var directory = textDirectory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
    }

    private func loadForUpdate<Value: Decodable>(
        _ file: URL, default empty: Value, recoverUnreadable: Bool, privateText: Bool = false
    ) throws -> (contents: Value, recovered: Bool) {
        do {
            return (try load(from: file, default: empty), false)
        } catch is DecodingError where recoverUnreadable {
            if privateText { try prepareTextDirectory() }
            let backup = file.appendingPathExtension(UUID().uuidString + ".unreadable")
            try FileManager.default.copyItem(at: file, to: backup)
            return (empty, true)
        }
    }

    private func update(
        recoverUnreadable: Bool = false, recoverUnreadableText: Bool = false,
        allowUnavailableText: Bool = false, structuredItem: UUID? = nil,
        requiresNotes: (DailyChecklist.Item) -> Bool = { _ in false },
        reservedNewItemID: UUID? = nil, requireReadableStructuredLegacy: Bool = false,
        _ edit: (inout DailyChecklist) throws -> Void
    ) throws -> DailyChecklist {
        if let continuity, !recoverUnreadable && !recoverUnreadableText {
            if requireReadableStructuredLegacy { _ = try load(from: url, default: DailyChecklist()) }
            let legacy = availableLegacyForSync()
            return try continuity.transaction(in: .checklist) { transaction in
                transaction.importLegacy(try Self.syncPayloads(for: legacy.checklist))
                #if !os(watchOS)
                if let reservedNewItemID, transaction.containsVersion(for: reservedNewItemID.uuidString + "/item") {
                    throw AnchorCommandError.stale
                }
                #endif
                let prior = try Self.checklist(from: transaction.payloads)
                if legacy.textStorage != .available {
                    let item = prior.items.first { $0.id == structuredItem }
                    guard item.map(requiresNotes) != true,
                          allowUnavailableText || item?.kind == .checkbox || item?.kind == .number else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
                var next = prior
                try edit(&next)
                try Self.commitChanges(from: prior, to: next, in: &transaction)
                return next
            }
        }
        var coordinationError: NSError?
        var result: Result<DailyChecklist, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { file in
            result = Result {
                let structured = try loadForUpdate(file, default: DailyChecklist(), recoverUnreadable: recoverUnreadable)
                let recoverPrivate = recoverUnreadable || recoverUnreadableText
                var recoveryFailed = false
                let structuredTarget = structured.contents.items.first { $0.id == structuredItem }
                let text: (contents: DailyChecklist, recovered: Bool)
                do {
                    text = try loadForUpdate(textURL, default: DailyChecklist(), recoverUnreadable: recoverPrivate, privateText: true)
                } catch where recoverPrivate || allowUnavailableText || structuredTarget != nil {
                    recoveryFailed = recoverPrivate
                    text = (DailyChecklist(), false)
                }
                let notes: (contents: [UUID: [String: String]], recovered: Bool)
                do {
                    notes = try loadForUpdate(notesURL, default: [:], recoverUnreadable: recoverPrivate, privateText: true)
                } catch where recoverPrivate || structuredTarget.map(requiresNotes) != true {
                    if recoverPrivate { recoveryFailed = true }
                    notes = ([:], false)
                }
                var checklist = combined(structured.contents, text.contents, notes.contents)
                try edit(&checklist)
                let nextStructured = partition(checklist, text: false)
                let nextText = partition(checklist, text: true)
                if structured.recovered || nextStructured != structured.contents {
                    try JSONEncoder().encode(nextStructured).write(to: file, options: .atomic)
                }
                var repairedFile = structured.recovered
                func writePrivate<Value: Encodable>(_ value: Value, at path: URL, recovered: Bool) throws {
                    do {
                        try prepareTextDirectory()
                        try JSONEncoder().encode(value).write(to: path, options: .atomic)
                        repairedFile = repairedFile || recovered
                    } catch where recoverPrivate {
                        recoveryFailed = true
                    }
                }
                if text.recovered || nextText != text.contents {
                    try writePrivate(nextText, at: textURL, recovered: text.recovered)
                }
                let nextNotes = checklist.notes ?? [:]
                if notes.recovered || nextNotes != notes.contents {
                    try writePrivate(nextNotes, at: notesURL, recovered: notes.recovered)
                }
                if recoveryFailed {
                    throw repairedFile ? EditError.privateRecoveryPartial : EditError.privateRecoveryFailed
                }
                return combined(nextStructured, nextText, nextNotes)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }
}


private extension DailyChecklistStore {
    struct SyncedItem: Codable {
        let title: String
        let kind: String
        let rank: Int
    }

    static func syncPayloads(for checklist: DailyChecklist, ranks: [UUID: Int] = [:]) throws -> [String: Data] {
        var payloads: [String: Data] = [:]
        var nextRank = (ranks.values.max() ?? -1) + 1
        let archivedItems = checklist.archivedItems ?? []
        let archivedIDs = Set(archivedItems.map(\.id))
        for item in checklist.items + archivedItems {
            let key = item.id.uuidString
            let rank = ranks[item.id] ?? nextRank
            if ranks[item.id] == nil { nextRank += 1 }
            payloads[key + "/item"] = try AnchorContinuityRecords.encode(
                SyncedItem(title: item.title, kind: item.kind.rawValue, rank: rank)
            )
            if archivedIDs.contains(item.id) {
                payloads[key + "/archived"] = Data()
            }
            for date in item.checkedDates { payloads[key + "/check/" + date] = Data() }
            for (date, value) in item.numbers ?? [:] {
                payloads[key + "/number/" + date] = try AnchorContinuityRecords.encode(value)
            }
            for (date, note) in item.texts ?? checklist.notes?[item.id] ?? [:] {
                payloads[key + "/note/" + date] = try AnchorContinuityRecords.encode(note)
            }
        }
        return payloads
    }

    static func checklist(from payloads: [String: Data]) throws -> DailyChecklist {
        let groups = Dictionary(grouping: payloads.keys, by: { $0.split(separator: "/").first })
        let decoder = JSONDecoder()
        var entries: [(item: DailyChecklist.Item, rank: Int, archived: Bool)] = []
        var checklist = DailyChecklist()
        for (key, fields) in groups {
            guard let key, let id = UUID(uuidString: String(key)),
                  let metadata = payloads[String(key) + "/item"] else { continue }
            let info = try decoder.decode(SyncedItem.self, from: metadata)
            guard let kind = DailyChecklist.Item.Kind(rawValue: info.kind) else { continue }
            var item = DailyChecklist.Item(
                id: id, title: info.title, numbers: kind == .number ? [:] : nil, texts: kind == .text ? [:] : nil
            )
            for field in fields {
                let parts = field.split(separator: "/")
                guard parts.count == 3, let data = payloads[field] else { continue }
                let day = String(parts[2])
                switch parts[1] {
                case "check":
                    item.checkedDates.insert(day)
                case "number":
                    item.numbers?[day] = try decoder.decode(Double.self, from: data)
                case "note":
                    let text = try decoder.decode(String.self, from: data)
                    if kind == .text {
                        item.texts?[day] = text
                    } else {
                        var notes = checklist.notes ?? [:]
                        notes[id, default: [:]][day] = text
                        checklist.notes = notes
                    }
                default:
                    continue
                }
            }
            entries.append((item, info.rank, payloads[String(key) + "/archived"] != nil))
        }
        let ordered = entries.sorted {
            ($0.rank, $0.item.id.uuidString) < ($1.rank, $1.item.id.uuidString)
        }
        checklist.items = ordered.filter { !$0.archived }.map(\.item)
        let archive = ordered.filter {
            $0.archived && (!$0.item.loggedDates.isEmpty || checklist.notes?[$0.item.id]?.isEmpty == false)
        }.map(\.item)
        checklist.archivedItems = archive.isEmpty ? nil : archive
        return checklist
    }

    static func commitChanges(from prior: DailyChecklist, to next: DailyChecklist,
                              in transaction: inout AnchorContinuityRecords.Transaction) throws {
        let decoder = JSONDecoder()
        let ranks: [UUID: Int] = try transaction.payloads.reduce(into: [:]) { ranks, entry in
            guard entry.key.hasSuffix("/item"), let id = UUID(uuidString: String(entry.key.dropLast(5))) else { return }
            ranks[id] = try decoder.decode(SyncedItem.self, from: entry.value).rank
        }
        let before = try syncPayloads(for: prior, ranks: ranks)
        var after = try syncPayloads(for: next, ranks: ranks)
        let retained = Set((next.items + (next.archivedItems ?? [])).map(\.id))
        for removed in prior.items where !retained.contains(removed.id) {
            let prefix = removed.id.uuidString
            after[prefix + "/item"] = before[prefix + "/item"]
            after[prefix + "/archived"] = Data()
        }
        for key in Set(before.keys).union(after.keys) where before[key] != after[key] {
            transaction.put(after[key], for: key)
        }
    }
}

#if !os(watchOS)
extension DailyChecklistStore {
    static func hostedItemPayload(title: String, kind: String, rank: Int) throws -> Data {
        guard kind == "checkbox" || kind == "number" else { throw AnchorHostedProjection.Error.invalidSource }
        return try AnchorContinuityRecords.encode(SyncedItem(title:title,kind:kind,rank:rank))
    }

    static func hostedItemKind(_ payload: Data) throws -> String {
        try JSONDecoder().decode(SyncedItem.self,from:payload).kind
    }

    @MainActor func hostedProjection() throws -> [AnchorHostedRecord] {
        guard let continuity else { throw AnchorHostedProjection.Error.invalidSource }
        // Check the structured source is readable. Private text/notes remain
        // in their existing local files and continuity records.
        let structured = try load(from: url, default: DailyChecklist())
        return try continuity.inspect(in: .checklist) { transaction in
            transaction.importLegacy(try Self.syncPayloads(for: structured))
            let values = transaction.payloads
            let keysByItem = Dictionary(grouping: transaction.recordKeys) { $0.split(separator: "/").first.map(String.init) ?? "" }
            var rows: [AnchorHostedRecord] = []
            for (key, payload) in values where key.hasSuffix("/item") {
                let parts = key.split(separator: "/")
                guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { throw AnchorHostedProjection.Error.invalidSource }
                let item = try JSONDecoder().decode(SyncedItem.self, from: payload)
                guard item.kind == DailyChecklist.Item.Kind.checkbox.rawValue || item.kind == DailyChecklist.Item.Kind.number.rawValue else { continue }
                let nativeID = String(parts[0]); let identity = id.uuidString.lowercased()
                rows.append(try AnchorHostedRecord(kind: "checklistItem", id: identity,
                    fields: ["title": item.title, "kind": item.kind, "rank": item.rank,
                             "archived": values[nativeID + "/archived"] != nil]))
                let readingKind = item.kind == "checkbox" ? "check" : "number"
                for reading in keysByItem[nativeID] ?? [] where reading.hasPrefix(nativeID + "/" + readingKind + "/") {
                    let parts = reading.split(separator: "/")
                    guard parts.count == 3 else { throw AnchorHostedProjection.Error.invalidSource }
                    let day = try AnchorHostedProjection.day(String(parts[2]))
                    let kind = readingKind == "check" ? "checklistCheck" : "checklistNumber"
                    let fields: [String: Any]?
                    if let value = values[reading] {
                        if readingKind == "check" { fields = ["itemID": identity, "day": day, "checked": true] }
                        else { fields = ["itemID": identity, "day": day, "value": try JSONDecoder().decode(Double.self, from: value)] }
                    } else { fields = nil }
                    rows.append(try AnchorHostedRecord(kind: kind, id: "\(identity)/\(day)", fields: fields))
                }
            }
            return rows
        }
    }
}
#endif
