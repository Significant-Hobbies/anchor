import Foundation

public struct DailyChecklist: Codable, Equatable {
    public struct Item: Codable, Identifiable, Equatable {
        public let id: UUID
        public fileprivate(set) var title: String
        fileprivate var checkedDates: Set<String> = []
        // Legacy checkboxes decode without either of these keys.
        fileprivate var numbers: [String: Double]?
        fileprivate var texts: [String: String]?

        public enum Kind: String, CaseIterable, Identifiable {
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
            case .text: text(on: date) != nil
            }
        }

        fileprivate var loggedDates: Set<String> {
            if let texts { return Set(texts.keys) }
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

    public struct History: Equatable {
        public struct Day: Equatable, Identifiable {
            public let date: Date
            public let items: [Reading]
            public var id: Date { date }
        }

        public struct Reading: Equatable, Identifiable {
            public let id: UUID
            public let title: String
            public let number: Double?
            public let text: String?
            public var kind: Item.Kind {
                if text != nil { return .text }
                if number != nil { return .number }
                return .checkbox
            }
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
        public var daysWithChecks: Int { days.count(where: { day in day.items.contains { $0.kind == .checkbox } }) }
    }

    public func history(in period: DateInterval, timeZone: TimeZone = .current) -> History {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: period.start)
        let end = calendar.startOfDay(for: period.end)
        struct Key: Hashable {
            let title: String
            let kind: Item.Kind
            let textItemID: UUID?
        }
        var itemsByDay: [Date: [Key: History.Reading]] = [:]
        for item in items + (archivedItems ?? []) {
            let itemKey = Key(title: item.title.lowercased(), kind: item.kind, textItemID: item.kind == .text ? item.id : nil)
            for key in item.loggedDates {
                let parts = key.split(separator: "-").compactMap { Int($0) }
                guard parts.count == 3,
                      let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
                      date >= start, date <= end,
                      Self.dateKey(for: date, timeZone: timeZone) == key,
                      itemsByDay[date]?[itemKey] == nil else { continue }
                itemsByDay[date, default: [:]][itemKey] = .init(
                    id: item.id, title: item.title, number: item.number(on: key), text: item.text(on: key)
                )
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
        let readings = days.flatMap(\.items)
        let checks = Dictionary(grouping: readings.filter { $0.kind == .checkbox }, by: { $0.title.lowercased() })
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
    private var textURL: URL { textDirectory.appendingPathComponent("entries.json") }

    public init(storeURL: URL) {
        url = storeURL.appendingPathExtension("daily-checklist.json")
        textDirectory = storeURL.appendingPathExtension("daily-checklist-text")
    }

    public func load() throws -> DailyChecklist {
        try combined(load(from: url), load(from: textURL))
    }

    public enum TextStorageStatus: Equatable {
        case available, unreadable, unavailable
    }

    public func loadAvailable() throws -> (checklist: DailyChecklist, textStorage: TextStorageStatus) {
        let structured = try load(from: url)
        do {
            return (try combined(structured, load(from: textURL)), .available)
        } catch is DecodingError {
            return (structured, .unreadable)
        } catch {
            return (structured, .unavailable)
        }
    }

    public func add(_ title: String, kind: DailyChecklist.Item.Kind = .checkbox) throws -> DailyChecklist {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return try load() }
        return try update(allowUnavailableText: kind != .text) {
            $0.items.append(.init(
                id: UUID(), title: title, numbers: kind == .number ? [:] : nil, texts: kind == .text ? [:] : nil
            ))
        }
    }

    public func remove(_ id: UUID) throws -> DailyChecklist {
        try update(structuredItem: id) { checklist in
            guard let index = checklist.items.firstIndex(where: { $0.id == id }) else { return }
            let item = checklist.items.remove(at: index)
            if !item.loggedDates.isEmpty {
                checklist.archivedItems = (checklist.archivedItems ?? []) + [item]
            }
        }
    }

    public func rename(_ id: UUID, to title: String) throws -> DailyChecklist {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw EditError.emptyTitle }
        return try update(structuredItem: id) { checklist in
            guard let index = checklist.items.firstIndex(where: { $0.id == id }) else {
                throw EditError.itemRemoved
            }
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
                guard !checklist.items.contains(where: { matches($0, key: key) }) else {
                    throw EditError.titleAlreadyUsed
                }
                guard checklist.archivedItems?.contains(where: { matches($0, key: key) }) != true else {
                    throw EditError.archivedTitleAlreadyUsed
                }
            }
            checklist.items[index].title = title
            let anotherItemKeepsOldName = checklist.items.contains {
                $0.id != id && matches($0, key: oldKey)
            }
            if !anotherItemKeepsOldName, var archive = checklist.archivedItems {
                for index in archive.indices where matches(archive[index], key: oldKey) {
                    archive[index].title = title
                }
                checklist.archivedItems = archive
            }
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
    }

    public func setChecked(_ checked: Bool, itemID: UUID, on day: String,
                           now: () -> Date = Date.init, timeZone: () -> TimeZone = { .current }) throws -> DailyChecklist {
        try editItem(itemID, kind: .checkbox, on: day, now: now, timeZone: timeZone) { item in
            if checked {
                item.checkedDates.insert(day)
            } else {
                item.checkedDates.remove(day)
            }
        }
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

    private func editItem(_ id: UUID, kind: DailyChecklist.Item.Kind, on day: String, now: () -> Date,
                          timeZone: () -> TimeZone, edit: (inout DailyChecklist.Item) -> Void) throws -> DailyChecklist {
        try update(allowUnavailableText: kind != .text) { checklist in
            guard DailyChecklist.availableDates(at: now(), timeZone: timeZone()).contains(day)
            else { throw EditError.dateClosed }
            guard let index = checklist.items.firstIndex(where: { $0.id == id }) else { throw EditError.itemRemoved }
            guard checklist.items[index].kind == kind else { throw EditError.wrongItemKind }
            edit(&checklist.items[index])
        }
    }

    public func recover() throws -> DailyChecklist {
        try update(recoverUnreadable: true) { _ in }
    }

    public func recoverText() throws -> DailyChecklist {
        try update(recoverUnreadableText: true) { _ in }
    }

    private func load(from file: URL) throws -> DailyChecklist {
        do {
            return try JSONDecoder().decode(DailyChecklist.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return DailyChecklist()
        }
    }

    private func combined(_ structured: DailyChecklist, _ text: DailyChecklist) -> DailyChecklist {
        var checklist = structured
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

    private func loadForUpdate(_ file: URL, recoverUnreadable: Bool, privateText: Bool = false)
        throws -> (contents: DailyChecklist, recovered: Bool) {
        do {
            return (try load(from: file), false)
        } catch is DecodingError where recoverUnreadable {
            if privateText { try prepareTextDirectory() }
            let backup = file.appendingPathExtension(UUID().uuidString + ".unreadable")
            try FileManager.default.copyItem(at: file, to: backup)
            return (DailyChecklist(), true)
        }
    }

    private func update(
        recoverUnreadable: Bool = false, recoverUnreadableText: Bool = false,
        allowUnavailableText: Bool = false, structuredItem: UUID? = nil,
        _ edit: (inout DailyChecklist) throws -> Void
    ) throws -> DailyChecklist {
        var coordinationError: NSError?
        var result: Result<DailyChecklist, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { file in
            result = Result {
                let structured = try loadForUpdate(file, recoverUnreadable: recoverUnreadable)
                let text: (contents: DailyChecklist, recovered: Bool)
                do {
                    text = try loadForUpdate(textURL, recoverUnreadable: recoverUnreadable || recoverUnreadableText, privateText: true)
                } catch where allowUnavailableText || structured.contents.items.contains(where: { $0.id == structuredItem }) {
                    text = (DailyChecklist(), false)
                }
                var checklist = combined(structured.contents, text.contents)
                try edit(&checklist)
                let nextStructured = partition(checklist, text: false)
                let nextText = partition(checklist, text: true)
                if structured.recovered || nextStructured != structured.contents {
                    try JSONEncoder().encode(nextStructured).write(to: file, options: .atomic)
                }
                if text.recovered || nextText != text.contents {
                    try prepareTextDirectory()
                    try JSONEncoder().encode(nextText).write(to: textURL, options: .atomic)
                }
                return combined(nextStructured, nextText)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }
}
