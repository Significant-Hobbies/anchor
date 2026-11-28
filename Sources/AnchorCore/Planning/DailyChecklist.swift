import Foundation

public struct DailyChecklist: Codable, Equatable {
    public struct Item: Codable, Identifiable, Equatable {
        public let id: UUID
        public let title: String
        fileprivate var checkedDates: Set<String> = []

        public func isChecked(on date: String) -> Bool {
            checkedDates.contains(date)
        }
    }

    public fileprivate(set) var items: [Item] = []
    // Optional for files saved before checklist history was introduced.
    fileprivate var archivedItems: [Item]?

    public struct History: Equatable {
        public struct Day: Equatable, Identifiable {
            public let date: Date
            public let items: [Item]
            public var id: Date { date }
        }

        public struct ItemTotal: Equatable, Identifiable {
            public let title: String
            public let count: Int
            public var id: String { title.lowercased() }
        }

        public let days: [Day]
        public let itemTotals: [ItemTotal]
        public var completions: Int { itemTotals.reduce(0) { $0 + $1.count } }
    }

    public func history(in period: DateInterval, timeZone: TimeZone = .current) -> History {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: period.start)
        let end = calendar.startOfDay(for: period.end)
        var itemsByDay: [Date: [String: Item]] = [:]
        var totals: [String: History.ItemTotal] = [:]
        for item in items + (archivedItems ?? []) {
            let dates = item.checkedDates.compactMap { key -> Date? in
                let parts = key.split(separator: "-").compactMap { Int($0) }
                guard parts.count == 3,
                      let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
                      date >= start, date <= end,
                      Self.dateKey(for: date, timeZone: timeZone) == key else { return nil }
                return date
            }
            let key = item.title.lowercased()
            let newDates = dates.filter { itemsByDay[$0]?[key] == nil }
            guard !newDates.isEmpty else { continue }
            let previous = totals[key]
            totals[key] = .init(title: previous?.title ?? item.title, count: (previous?.count ?? 0) + newDates.count)
            for date in newDates { itemsByDay[date, default: [:]][key] = item }
        }
        let days = itemsByDay.map { date, items in
            History.Day(date: date, items: items.values.sorted { $0.title.lowercased() < $1.title.lowercased() })
        }.sorted { $0.date > $1.date }
        let itemTotals = totals.values.sorted {
            $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count
        }
        return History(days: days, itemTotals: itemTotals)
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
}

public struct DailyChecklistStore {
    private let url: URL

    public init(storeURL: URL) {
        url = storeURL.appendingPathExtension("daily-checklist.json")
    }

    public func load() throws -> DailyChecklist {
        try load(from: url)
    }

    public func add(_ title: String) throws -> DailyChecklist {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return try load() }
        return try update { $0.items.append(.init(id: UUID(), title: title)) }
    }

    public func remove(_ id: UUID) throws -> DailyChecklist {
        try update { checklist in
            guard let index = checklist.items.firstIndex(where: { $0.id == id }) else { return }
            let item = checklist.items.remove(at: index)
            if !item.checkedDates.isEmpty {
                checklist.archivedItems = (checklist.archivedItems ?? []) + [item]
            }
        }
    }

    public enum EditError: Error {
        case dateClosed
        case itemRemoved
    }

    public func setChecked(_ checked: Bool, itemID: UUID, on day: String,
                           now: () -> Date = Date.init, timeZone: () -> TimeZone = { .current }) throws -> DailyChecklist {
        try update { checklist in
            let dates = DailyChecklist.availableDates(at: now(), timeZone: timeZone())
            guard dates.contains(day) else { throw EditError.dateClosed }
            guard let index = checklist.items.firstIndex(where: { $0.id == itemID }) else { throw EditError.itemRemoved }
            if checked {
                checklist.items[index].checkedDates.insert(day)
            } else {
                checklist.items[index].checkedDates.remove(day)
            }
        }
    }

    public func recover() throws -> DailyChecklist {
        try update(recoverUnreadable: true) { _ in }
    }

    private func load(from file: URL) throws -> DailyChecklist {
        do {
            return try JSONDecoder().decode(DailyChecklist.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return DailyChecklist()
        }
    }

    private func update(recoverUnreadable: Bool = false, _ edit: (inout DailyChecklist) throws -> Void) throws -> DailyChecklist {
        var coordinationError: NSError?
        var result: Result<DailyChecklist, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { file in
            result = Result {
                var checklist: DailyChecklist
                do {
                    checklist = try load(from: file)
                } catch is DecodingError where recoverUnreadable {
                    let backup = file.appendingPathExtension(UUID().uuidString + ".unreadable")
                    try FileManager.default.copyItem(at: file, to: backup)
                    checklist = DailyChecklist()
                }
                try edit(&checklist)
                try JSONEncoder().encode(checklist).write(to: file, options: .atomic)
                return checklist
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }
}
