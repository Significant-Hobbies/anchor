import Foundation
import SwiftData

/// The appearance of every full Anchor app. `system` deliberately follows each
/// device; explicit light or dark choices travel with the private CloudKit store.
public enum AnchorAppearance: String, CaseIterable, Codable, Sendable {
    case system
    case light
    case dark

    public var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

/// A CloudKit-safe owner preference. Multiple records are tolerated because
/// two offline devices may each create the first record; the newest update wins.
@Model
public final class AnchorPreferences {
    public var id: UUID = UUID()
    public var appearanceRaw: String = AnchorAppearance.dark.rawValue
    /// The timetable's default window, stored as hours since midnight; entries
    /// and the current hour may still expand it so nothing is ever hidden.
    public var timetableStartHour: Int = 7
    public var timetableEndHour: Int = 22
    public var timetableShowsLivedTrace: Bool = true
    public var timetableDimsFinished: Bool = true
    public var updatedAt: Date = Date()
    public var timetableHourHeight: Double?
    public var timetableGridMinutes: Int?
    public var plannerReminderLeadMinutes: Int?

    public init(
        id: UUID = UUID(),
        appearance: AnchorAppearance = .dark,
        timetableStartHour: Int = 7,
        timetableEndHour: Int = 22,
        timetableShowsLivedTrace: Bool = true,
        timetableDimsFinished: Bool = true,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.appearance = appearance
        self.timetableStartHour = timetableStartHour
        self.timetableEndHour = timetableEndHour
        self.timetableShowsLivedTrace = timetableShowsLivedTrace
        self.timetableDimsFinished = timetableDimsFinished
        self.updatedAt = updatedAt
    }

    public var appearance: AnchorAppearance {
        get { AnchorAppearance(rawValue: appearanceRaw) ?? .dark }
        set { appearanceRaw = newValue.rawValue }
    }
}

/// One deterministic policy is used by Settings and every platform root.
public enum AnchorPreferencesPolicy {
    public static func latest(in records: [AnchorPreferences]) -> AnchorPreferences? {
        records.max { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt {
                lhs.id.uuidString < rhs.id.uuidString
            } else {
                lhs.updatedAt < rhs.updatedAt
            }
        }
    }

    public static func configured<Value>(
        _ keyPath: KeyPath<AnchorPreferences, Value?>, in records: [AnchorPreferences]
    ) -> Value? {
        latest(in: records.filter { $0[keyPath: keyPath] != nil })?[keyPath: keyPath]
    }

    @MainActor
    public static func set<Value>(
        _ value: Value, for keyPath: ReferenceWritableKeyPath<AnchorPreferences, Value?>,
        in container: ModelContainer
    ) throws {
        let context = ModelContext(container)
        let records = try context.fetch(FetchDescriptor<AnchorPreferences>())
        let record = latest(in: records) ?? AnchorPreferences()
        if record.modelContext == nil { context.insert(record) }
        record[keyPath: keyPath] = value
        record.updatedAt = Date()
        try context.save()
    }

    /// Older versions used device preferences. Populate the shared store only
    /// for settings with no prior owner selection in SwiftData.
    @MainActor
    public static func importPlannerPreferences(
        hourHeight: Double?, gridMinutes: Int?, reminderLead: Int?, into container: ModelContainer
    ) throws {
        let context = ModelContext(container)
        let records = try context.fetch(FetchDescriptor<AnchorPreferences>())
        let record = latest(in: records) ?? AnchorPreferences(updatedAt: .distantPast)
        if let hourHeight, configured(\.timetableHourHeight, in: records) == nil { record.timetableHourHeight = hourHeight }
        if let gridMinutes, configured(\.timetableGridMinutes, in: records) == nil { record.timetableGridMinutes = gridMinutes }
        if let reminderLead, configured(\.plannerReminderLeadMinutes, in: records) == nil { record.plannerReminderLeadMinutes = reminderLead }
        if record.modelContext == nil,
           record.timetableHourHeight != nil || record.timetableGridMinutes != nil || record.plannerReminderLeadMinutes != nil {
            context.insert(record)
        }
        if context.hasChanges { try context.save() }
    }

    public static func appearance(in records: [AnchorPreferences]) -> AnchorAppearance {
        latest(in: records)?.appearance ?? .dark
    }
}
