import Foundation
import SwiftData

// MARK: - Behavioral profile

/// A private, editable description of the patterns a person wants to notice and
/// the parts of life they want to make room for. These raw values deliberately
/// stay out of Hub summaries.
@Model
public final class BehaviorProfile {
    public var id: UUID = UUID()
    public var selectedPatternRawValues: [String] = []
    public var desiredDirectionRawValues: [String] = []
    public var updatedAt: Date = Date()

    public init(
        id: UUID = UUID(),
        selectedPatterns: Set<BehaviorPattern> = [],
        desiredDirections: Set<LifeDirection> = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.selectedPatterns = selectedPatterns
        self.desiredDirections = desiredDirections
        self.updatedAt = updatedAt
    }

    public var selectedPatterns: Set<BehaviorPattern> {
        get { Set(selectedPatternRawValues.compactMap(BehaviorPattern.init(rawValue:))) }
        set { selectedPatternRawValues = newValue.map(\.rawValue).sorted() }
    }

    public var desiredDirections: Set<LifeDirection> {
        get { Set(desiredDirectionRawValues.compactMap(LifeDirection.init(rawValue:))) }
        set { desiredDirectionRawValues = newValue.map(\.rawValue).sorted() }
    }
}

public enum BehaviorPattern: String, CaseIterable, Codable, Hashable, Sendable {
    case television, streaming, films, shortVideo, socialFeeds, newsScroll
    case webBrowsing, rabbitHoles, consoleGaming, handheldGaming, music, podcasts
    case snacking, takeaway, sweets, coffee, alcohol, onlineShopping, windowShopping
    case napping, lyingIn, texting, videoCalls, hangingOut

    public var label: String {
        switch self {
        case .television: "Watching TV"
        case .streaming: "Streaming a series"
        case .films: "Watching films"
        case .shortVideo: "Short videos"
        case .socialFeeds: "Social feeds"
        case .newsScroll: "Reading the news"
        case .webBrowsing: "Browsing the web"
        case .rabbitHoles: "Rabbit holes"
        case .consoleGaming: "Console gaming"
        case .handheldGaming: "Handheld gaming"
        case .music: "Listening to music"
        case .podcasts: "Listening to podcasts"
        case .snacking: "Snacking"
        case .takeaway: "Ordering takeaway"
        case .sweets: "Something sweet"
        case .coffee: "Having coffee"
        case .alcohol: "Having a drink"
        case .onlineShopping: "Shopping online"
        case .windowShopping: "Browsing shops"
        case .napping: "Taking a nap"
        case .lyingIn: "Lying in"
        case .texting: "Texting"
        case .videoCalls: "Video calling"
        case .hangingOut: "Hanging out"
        }
    }

    /// Matches the original Indulge asset filename and asset-catalog name.
    public var artworkName: String { "Pattern-\(rawValue)" }

    public var symbolName: String {
        switch self {
        case .television: "tv"
        case .streaming: "play.rectangle.on.rectangle"
        case .films: "film"
        case .shortVideo: "play.square.stack"
        case .socialFeeds: "person.2.wave.2"
        case .newsScroll: "newspaper"
        case .webBrowsing: "globe"
        case .rabbitHoles: "arrow.down.to.line.compact"
        case .consoleGaming: "gamecontroller"
        case .handheldGaming: "arcade.stick.console"
        case .music: "music.note"
        case .podcasts: "waveform"
        case .snacking: "takeoutbag.and.cup.and.straw"
        case .takeaway: "scooter"
        case .sweets: "birthday.cake"
        case .coffee: "cup.and.saucer"
        case .alcohol: "wineglass"
        case .onlineShopping: "cart"
        case .windowShopping: "bag"
        case .napping: "bed.double"
        case .lyingIn: "zzz"
        case .texting: "message"
        case .videoCalls: "video"
        case .hangingOut: "person.3"
        }
    }
}

public enum LifeDirection: String, CaseIterable, Codable, Hashable, Sendable {
    case sleep, presence, relationships, creativity, movement, calm, focus, selfTrust

    public var label: String {
        switch self {
        case .sleep: "Better sleep"
        case .presence: "More presence"
        case .relationships: "Closer relationships"
        case .creativity: "More creativity"
        case .movement: "More movement"
        case .calm: "A calmer mind"
        case .focus: "Deeper focus"
        case .selfTrust: "More self-trust"
        }
    }

    public var symbolName: String {
        switch self {
        case .sleep: "moon.zzz.fill"
        case .presence: "eye.fill"
        case .relationships: "person.2.fill"
        case .creativity: "paintbrush.fill"
        case .movement: "figure.walk"
        case .calm: "water.waves"
        case .focus: "scope"
        case .selfTrust: "checkmark.seal.fill"
        }
    }

    public var artworkName: String { "Direction-\(rawValue)" }
}

// MARK: - Schedule models

/// A reusable weekly rule. Ordinary rules materialize dated plan blocks;
/// behavior habits stay available until the owner deliberately places them.
@Model
public final class ScheduleTemplate {
    public var id: UUID = UUID()
    public var projectID: UUID?
    public var title: String = ""
    public var details: String = ""
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()
    public var archivedAt: Date?
    public var startMinutesFromMidnight: Int = 540
    public var plannedSeconds: Int = 1_500
    /// Monday is bit 0 through Sunday at bit 6. Zero means every day.
    public var weekdayMask: Int = 0
    public var kindRaw: String = PlanBlockKind.focus.rawValue
    public var flexibilityRaw: String = ScheduleFlexibility.flexible.rawValue
    public var behaviorPatternRaw: String?
    public var lifeDirectionRaw: String?
    /// Behavior-change habits are intentionally separate from ordinary recurring
    /// schedule items so their weekly progress and upgrade streak stay distinct.
    public var isBehaviorHabit: Bool = false
    /// Existing habits default to keeping their former clock time as a gentle
    /// suggestion. New habits can turn this off and remain available all day.
    public var habitUsesSuggestedTime: Bool = true
    public var habitVersion: Int = 1
    public var graduatedAt: Date?
    public var habitLevelStartedAt: Date?
    public var lastProgressPromptedAt: Date?

    public init(
        id: UUID = UUID(),
        projectID: UUID? = nil,
        title: String,
        details: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        startMinutesFromMidnight: Int,
        plannedSeconds: Int,
        weekdays: Set<ScheduleWeekday> = [],
        kind: PlanBlockKind = .focus,
        flexibility: ScheduleFlexibility = .flexible,
        behaviorPattern: BehaviorPattern? = nil,
        lifeDirection: LifeDirection? = nil,
        isBehaviorHabit: Bool = false,
        habitUsesSuggestedTime: Bool = true,
        habitVersion: Int = 1,
        graduatedAt: Date? = nil,
        habitLevelStartedAt: Date? = nil,
        lastProgressPromptedAt: Date? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.details = details
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.startMinutesFromMidnight = min(1_439, max(0, startMinutesFromMidnight))
        self.plannedSeconds = max(60, plannedSeconds)
        self.weekdays = weekdays
        self.kind = kind
        self.flexibility = flexibility
        self.behaviorPattern = behaviorPattern
        self.lifeDirection = lifeDirection
        self.isBehaviorHabit = isBehaviorHabit
        self.habitUsesSuggestedTime = habitUsesSuggestedTime
        self.habitVersion = max(1, habitVersion)
        self.graduatedAt = graduatedAt
        self.habitLevelStartedAt = habitLevelStartedAt
        self.lastProgressPromptedAt = lastProgressPromptedAt
    }

    public var kind: PlanBlockKind {
        get { PlanBlockKind(rawValue: kindRaw) ?? .focus }
        set { kindRaw = newValue.rawValue }
    }

    public var flexibility: ScheduleFlexibility {
        get { ScheduleFlexibility(rawValue: flexibilityRaw) ?? .flexible }
        set { flexibilityRaw = newValue.rawValue }
    }

    public var behaviorPattern: BehaviorPattern? {
        get { behaviorPatternRaw.flatMap(BehaviorPattern.init(rawValue:)) }
        set { behaviorPatternRaw = newValue?.rawValue }
    }

    public var lifeDirection: LifeDirection? {
        get { lifeDirectionRaw.flatMap(LifeDirection.init(rawValue:)) }
        set { lifeDirectionRaw = newValue?.rawValue }
    }

    public var weekdays: Set<ScheduleWeekday> {
        get {
            guard weekdayMask != 0 else { return Set(ScheduleWeekday.allCases) }
            return Set(ScheduleWeekday.allCases.filter { weekdayMask & $0.bit != 0 })
        }
        set {
            weekdayMask = newValue.count == ScheduleWeekday.allCases.count
                ? 0
                : newValue.reduce(0) { $0 | $1.bit }
        }
    }

    public var isArchived: Bool { archivedAt != nil }
    public var isActiveBehaviorHabit: Bool {
        isBehaviorHabit && archivedAt == nil && graduatedAt == nil
    }
    public var currentHabitLevelStartedAt: Date { habitLevelStartedAt ?? createdAt }

    public var habitSuggestedMinutesFromMidnight: Int? {
        isBehaviorHabit && habitUsesSuggestedTime ? startMinutesFromMidnight : nil
    }

    public func habitSuggestedStart(on day: Date, calendar: Calendar = .current) -> Date? {
        guard let minutes = habitSuggestedMinutesFromMidnight else { return nil }
        return calendar.date(byAdding: .minute, value: minutes, to: calendar.startOfDay(for: day))
    }

    public func applies(to day: Date, calendar: Calendar = .current) -> Bool {
        !isArchived && weekdays.contains(ScheduleWeekday(day: day, calendar: calendar))
    }
}

/// Explicit evidence that a habit happened without requiring a timed plan
/// block. Keeping this separate prevents Anchor from inventing elapsed time.
@Model
public final class HabitCompletion {
    public var id: UUID = UUID()
    public var habitID: UUID = UUID()
    public var day: Date = Date()
    public var isCompleted: Bool = true
    public var completedAt: Date?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()

    public init(
        id: UUID = UUID(),
        habitID: UUID,
        day: Date,
        isCompleted: Bool = true,
        completedAt: Date? = Date(),
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.habitID = habitID
        self.day = day
        self.isCompleted = isCompleted
        self.completedAt = completedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func snapshot() -> HabitCompletionRecord {
        HabitCompletionRecord(
            id: id,
            habitID: habitID,
            day: day,
            isCompleted: isCompleted,
            completedAt: completedAt,
            updatedAt: updatedAt
        )
    }
}

public struct HabitCompletionRecord: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var habitID: UUID
    public var day: Date
    public var isCompleted: Bool
    public var completedAt: Date?
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        habitID: UUID,
        day: Date,
        isCompleted: Bool = true,
        completedAt: Date? = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.habitID = habitID
        self.day = day
        self.isCompleted = isCompleted
        self.completedAt = completedAt
        self.updatedAt = updatedAt
    }
}

/// One intention at a concrete time on one concrete day.
@Model
public final class PlanBlock {
    public var id: UUID = UUID()
    public var templateID: UUID?
    /// The day this block originally represented in its recurring template.
    /// It stays stable if the owner moves that one occurrence.
    public var templateOccurrenceDay: Date?
    /// A personalized occurrence is historical user intent, not disposable
    /// template output. Later routine edits and archival must leave it alone.
    public var isTemplateOverride: Bool = false
    public var sessionID: UUID?
    public var projectID: UUID?
    public var title: String = ""
    public var details: String = ""
    public var plannedStart: Date = Date()
    public var plannedSeconds: Int = 1_500
    /// A standalone time log is evidence of activity without a corresponding plan.
    public var isUnplannedTimeLog: Bool = false
    @Attribute(.allowsCloudEncryption) var loggedTimeNotes: Data?

    private struct RecordedNoteContent: Codable, Equatable {
        var current: String
        var alternates: [String] = []
    }

    private var recordedNoteContent: RecordedNoteContent? {
        guard let loggedTimeNotes else { return nil }
        return (try? JSONDecoder().decode(RecordedNoteContent.self, from: loggedTimeNotes))
            ?? RecordedNoteContent(current: String(decoding: loggedTimeNotes, as: UTF8.self))
    }

    public var recordedNotes: String {
        get { isUnplannedTimeLog ? recordedNoteContent?.current ?? details : details }
        set {
            guard isUnplannedTimeLog else {
                details = newValue
                return
            }
            var content = recordedNoteContent ?? RecordedNoteContent(current: newValue)
            content.current = newValue
            if !details.isEmpty, details != newValue, !content.alternates.contains(details) {
                content.alternates.append(details)
            }
            if let encoded = try? AnchorContinuityRecords.encode(content) {
                loggedTimeNotes = encoded
                details = ""
            }
        }
    }

    public var retainedRecordedNotes: [String] {
        recordedNoteContent?.alternates ?? []
    }

    func migrateRecordedNotes() {
        guard isUnplannedTimeLog, !details.isEmpty else { return }
        recordedNotes = recordedNoteContent?.current ?? details
    }
    public var actualStartedAt: Date?
    public var actualEndedAt: Date?
    public var stateRaw: String = PlanBlockState.planned.rawValue
    public var kindRaw: String = PlanBlockKind.focus.rawValue
    public var flexibilityRaw: String = ScheduleFlexibility.flexible.rawValue
    public var behaviorPatternRaw: String?
    public var lifeDirectionRaw: String?
    /// Apple Reminders linkage. Optional so the schema stays CloudKit-safe;
    /// `nil` means the block has never been exported.
    public var reminderExternalIdentifier: String?
    public var reminderLastSyncedAt: Date?
    /// Google Calendar import linkage (`GoogleCalendarEvent.linkKey`). `nil`
    /// means the block was authored locally, not imported.
    public var externalEventKey: String?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()

    public init(
        id: UUID = UUID(),
        templateID: UUID? = nil,
        templateOccurrenceDay: Date? = nil,
        isTemplateOverride: Bool = false,
        projectID: UUID? = nil,
        title: String,
        details: String = "",
        plannedStart: Date,
        plannedSeconds: Int,
        kind: PlanBlockKind = .focus,
        flexibility: ScheduleFlexibility = .flexible,
        behaviorPattern: BehaviorPattern? = nil,
        lifeDirection: LifeDirection? = nil
    ) {
        self.id = id
        self.templateID = templateID
        self.templateOccurrenceDay = templateOccurrenceDay
        self.isTemplateOverride = isTemplateOverride
        self.projectID = projectID
        self.title = title
        self.details = details
        self.plannedStart = plannedStart
        self.plannedSeconds = max(60, plannedSeconds)
        self.kind = kind
        self.flexibility = flexibility
        self.behaviorPattern = behaviorPattern
        self.lifeDirection = lifeDirection
    }

    public convenience init(template: ScheduleTemplate, day: Date, calendar: Calendar = .current) {
        let startOfDay = calendar.startOfDay(for: day)
        let start = calendar.date(
            byAdding: .minute,
            value: template.startMinutesFromMidnight,
            to: startOfDay
        ) ?? startOfDay
        self.init(
            templateID: template.id,
            templateOccurrenceDay: startOfDay,
            projectID: template.projectID,
            title: template.title,
            details: template.details,
            plannedStart: start,
            plannedSeconds: template.plannedSeconds,
            kind: template.kind,
            flexibility: template.flexibility,
            behaviorPattern: template.behaviorPattern,
            lifeDirection: template.lifeDirection
        )
    }

    public var state: PlanBlockState {
        get { PlanBlockState(rawValue: stateRaw) ?? .planned }
        set { stateRaw = newValue.rawValue; updatedAt = Date() }
    }

    public var kind: PlanBlockKind {
        get { PlanBlockKind(rawValue: kindRaw) ?? .focus }
        set { kindRaw = newValue.rawValue }
    }

    public var flexibility: ScheduleFlexibility {
        get { ScheduleFlexibility(rawValue: flexibilityRaw) ?? .flexible }
        set { flexibilityRaw = newValue.rawValue }
    }

    public var behaviorPattern: BehaviorPattern? {
        get { behaviorPatternRaw.flatMap(BehaviorPattern.init(rawValue:)) }
        set { behaviorPatternRaw = newValue?.rawValue }
    }

    public var lifeDirection: LifeDirection? {
        get { lifeDirectionRaw.flatMap(LifeDirection.init(rawValue:)) }
        set { lifeDirectionRaw = newValue?.rawValue }
    }

    public var plannedEnd: Date { plannedStart.addingTimeInterval(Double(plannedSeconds)) }

    /// Records the wall-clock span chosen in Log time. The scheduled fields
    /// remain independent from the owner-entered actual span.
    public func recordManualTime(start: Date, end: Date?, updatedAt now: Date) {
        actualStartedAt = start
        actualEndedAt = end
        state = end == nil ? .inProgress : .completed
        updatedAt = now
    }

    public func begin(at date: Date = Date()) {
        actualStartedAt = date
        actualEndedAt = nil
        state = .inProgress
    }

    public func complete(at date: Date = Date()) {
        if actualStartedAt != nil { actualEndedAt = date }
        state = .completed
    }
}

/// Explicit evidence about why reality diverged from a planned block.
@Model
public final class DivergenceEvent {
    public var id: UUID = UUID()
    public var blockID: UUID = UUID()
    public var sessionID: UUID?
    public var distractionID: UUID?
    public var occurredAt: Date = Date()
    public var kindRaw: String = DivergenceKind.unknown.rawValue
    public var evidenceRaw: String = DivergenceEvidence.userConfirmed.rawValue
    public var note: String = ""
    public var userConfirmed: Bool = true

    public init(
        id: UUID = UUID(),
        blockID: UUID,
        sessionID: UUID? = nil,
        distractionID: UUID? = nil,
        occurredAt: Date = Date(),
        kind: DivergenceKind,
        evidence: DivergenceEvidence = .userConfirmed,
        note: String = "",
        userConfirmed: Bool = true
    ) {
        self.id = id
        self.blockID = blockID
        self.sessionID = sessionID
        self.distractionID = distractionID
        self.occurredAt = occurredAt
        self.kind = kind
        self.evidence = evidence
        self.note = note
        self.userConfirmed = userConfirmed
    }

    public var kind: DivergenceKind {
        get { DivergenceKind(rawValue: kindRaw) ?? .unknown }
        set { kindRaw = newValue.rawValue }
    }

    public var evidence: DivergenceEvidence {
        get { DivergenceEvidence(rawValue: evidenceRaw) ?? .userConfirmed }
        set { evidenceRaw = newValue.rawValue }
    }
}

public enum PlanBlockKind: String, CaseIterable, Codable, Sendable {
    case focus, routine, commitment, rest, enjoyment

    public var label: String {
        switch self {
        case .focus: "Focus"
        case .routine: "Routine"
        case .commitment: "Commitment"
        case .rest: "Rest"
        case .enjoyment: "Enjoyment"
        }
    }

    public var symbolName: String {
        switch self {
        case .focus: "scope"
        case .routine: "repeat"
        case .commitment: "calendar"
        case .rest: "moon.zzz"
        case .enjoyment: "sparkles"
        }
    }
}

public enum ScheduleFlexibility: String, CaseIterable, Codable, Sendable {
    case fixed, flexible, optional

    public var label: String {
        switch self {
        case .fixed: "Fixed time"
        case .flexible: "Can move"
        case .optional: "Optional"
        }
    }
}

public enum PlanBlockState: String, CaseIterable, Codable, Sendable {
    case planned, inProgress, completed, skipped, moved
}

public enum DivergenceKind: String, CaseIterable, Codable, Sendable {
    case estimateOverrun, deliberateReplan, internalPull, externalInterruption, humanNeed, unknown

    public var label: String {
        switch self {
        case .estimateOverrun: "It needed more time"
        case .deliberateReplan: "I changed the plan"
        case .internalPull: "I went toward something else"
        case .externalInterruption: "Something came to me"
        case .humanNeed: "I needed food, rest, or recovery"
        case .unknown: "I’m not sure"
        }
    }

    public var symbolName: String {
        switch self {
        case .estimateOverrun: "hourglass"
        case .deliberateReplan: "arrow.triangle.branch"
        case .internalPull: "arrow.turn.down.right"
        case .externalInterruption: "bell.badge"
        case .humanNeed: "heart"
        case .unknown: "questionmark.circle"
        }
    }
}

public enum DivergenceEvidence: String, CaseIterable, Codable, Sendable {
    case userConfirmed, capturedInterruption, sessionTiming, scheduleChange, unknown
}

public enum ScheduleWeekday: Int, CaseIterable, Codable, Hashable, Sendable {
    case monday = 0, tuesday, wednesday, thursday, friday, saturday, sunday

    public init(day: Date, calendar: Calendar = .current) {
        let appleWeekday = calendar.component(.weekday, from: day) // Sunday = 1
        self = ScheduleWeekday(rawValue: (appleWeekday + 5) % 7) ?? .monday
    }

    public var bit: Int { 1 << rawValue }

    public var shortLabel: String {
        switch self {
        case .monday: "M"
        case .tuesday: "T"
        case .wednesday: "W"
        case .thursday: "T"
        case .friday: "F"
        case .saturday: "S"
        case .sunday: "S"
        }
    }

    public var compactLabel: String {
        switch self {
        case .monday: "Mon"
        case .tuesday: "Tue"
        case .wednesday: "Wed"
        case .thursday: "Thu"
        case .friday: "Fri"
        case .saturday: "Sat"
        case .sunday: "Sun"
        }
    }

    public var label: String {
        switch self {
        case .monday: "Monday"
        case .tuesday: "Tuesday"
        case .wednesday: "Wednesday"
        case .thursday: "Thursday"
        case .friday: "Friday"
        case .saturday: "Saturday"
        case .sunday: "Sunday"
        }
    }
}

// MARK: - Materialization

@MainActor
public struct DayPlanService {
    private let context: ModelContext
    public var calendar: Calendar

    public init(context: ModelContext, calendar: Calendar = .current) {
        self.context = context
        self.calendar = calendar
    }

    /// Remember the original day even if this occurrence was moved.
    public static func occurrenceKey(_ template: UUID, day: Date, calendar: Calendar) -> String {
        "routine:\(template.uuidString):\(DailyChecklist.dateKey(for: day, timeZone: calendar.timeZone))"
    }

    /// Delete one confirmed planner row. Never issue a provider mutation.
    public func deleteScheduledEntry(_ expected: PlanBlockRecord) throws {
        let removal = ModelContext(context.container)
        removal.autosaveEnabled = false
        let id = expected.id
        let matches = try removal.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }))
        guard matches.count == 1, let block = matches.first,
              block.externalEventKey == nil, !block.isUnplannedTimeLog,
              block.state != .inProgress, block.snapshot() == expected else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let endedSession: FocusSession?
        if let sessionID = block.sessionID {
            let sessions = try removal.fetch(FetchDescriptor<FocusSession>(predicate: #Predicate { $0.id == sessionID }))
            let linkedBlocks = try removal.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.sessionID == sessionID }))
            guard sessions.count == 1, let session = sessions.first, !session.isActive,
                  session.state == .finished, session.endedAt != nil, linkedBlocks.count == 1 else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            endedSession = session
        } else { endedSession = nil }
        guard let configuration = removal.container.configurations.first else { throw CocoaError(.validationMissingMandatoryProperty) }
        try DayLedgerStore(storeURL: configuration.url, container: removal.container)
            .stageScheduledRemoval(block, session: endedSession, context: removal, readLegacy: !configuration.isStoredInMemoryOnly)
        let key = block.templateID.map {
            Self.occurrenceKey($0, day: block.templateOccurrenceDay ?? block.plannedStart, calendar: calendar)
        } ?? "plan:\(id.uuidString)"
        removal.insert(RemovedCalendarOccurrence(eventKey: key, blockIDs: [id]))
        removal.delete(block)
        try removal.save()
        NotificationCenter.default.post(name: .actualEntriesChanged, object: nil)
    }

    /// Atomically remove all local copies of one occurrence and remember the decision.
    /// Session and divergence history have independent records and are kept.
    public func removeImportedEvent(key: String, mirrorKey: String? = nil) throws {
        guard GoogleCalendarEvent.linkedCalendar(key) != nil else { throw CocoaError(.validationMissingMandatoryProperty) }
        // An independent context keeps an unsuccessful delete from rolling back
        // unrelated planner edits and only commits this removal.
        let removal = ModelContext(context.container)
        removal.autosaveEnabled = false
        let blocks = try removal.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.externalEventKey == key }))
        func remove(_ copies: [PlanBlock], for eventKey: String) throws {
            let existing = FetchDescriptor<RemovedCalendarOccurrence>(predicate: #Predicate { $0.eventKey == eventKey })
            RemovedCalendarOccurrence.remember(key: eventKey, blockIDs: copies.map(\.id),
                                               existing: try removal.fetch(existing), in: removal)
            for block in copies { removal.delete(block) }
        }
        if let mirrorKey {
            let matches = try removal.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.externalEventKey == mirrorKey }))
            // Recheck the hidden copy after confirmation. Never discard newly claimed work.
            guard let original = blocks.first, mirrorKey != key,
                  GoogleCalendarEvent.linkedCalendar(mirrorKey) != nil,
                  matches.allSatisfy({ CalendarSyncPolicy.isUntouched($0.snapshot())
                      && $0.title == original.title && $0.plannedStart == original.plannedStart
                      && $0.plannedSeconds == original.plannedSeconds }) else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            if !matches.isEmpty { try remove(matches, for: mirrorKey) }
        }
        try remove(blocks, for: key)
        if removal.hasChanges { try removal.save() }
    }

    /// Materialize matching templates once for a day. No unique constraint is
    /// used because that would make the schema invalid for CloudKit.
    @discardableResult
    public func materialize(day: Date) throws -> [PlanBlock] {
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let allBlocks = try context.fetch(FetchDescriptor<PlanBlock>())
        let existing = allBlocks.filter {
            $0.plannedStart >= start && $0.plannedStart < end
        }
        let existingTemplateIDs = Set(allBlocks.filter {
            let occurrenceDay = $0.templateOccurrenceDay ?? $0.plannedStart
            return occurrenceDay >= start && occurrenceDay < end
        }.compactMap(\.templateID))
        let templates = try context.fetch(FetchDescriptor<ScheduleTemplate>())
        let removed = Set(try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).map(\.eventKey))
        var blocks = existing

        for template in templates where !template.isBehaviorHabit && template.applies(to: day, calendar: calendar) {
            guard !existingTemplateIDs.contains(template.id),
                  !removed.contains(Self.occurrenceKey(template.id, day: day, calendar: calendar)) else { continue }
            let block = PlanBlock(template: template, day: day, calendar: calendar)
            context.insert(block)
            blocks.append(block)
        }
        if context.hasChanges { try context.save() }
        return blocks.sorted { $0.plannedStart < $1.plannedStart }
    }

    /// Copy authored content only. Existing destination entries and both days'
    /// execution history remain untouched; copies are independent dated entries.
    @discardableResult
    public func copyDay(from sourceDay: Date, to targetDay: Date, including entryIDs: Set<UUID>? = nil) throws -> [PlanBlock] {
        guard !calendar.isDate(sourceDay, inSameDayAs: targetDay) else { return [] }
        let source = try context.fetch(FetchDescriptor<PlanBlock>()).filter {
            !$0.isUnplannedTimeLog && calendar.isDate($0.plannedStart, inSameDayAs: sourceDay) && (entryIDs?.contains($0.id) ?? true)
        }.sorted { $0.plannedStart < $1.plannedStart }
        let copies = source.map { block in
            let time = calendar.dateComponents([.hour, .minute, .second], from: block.plannedStart)
            let start = calendar.date(
                bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0,
                of: calendar.startOfDay(for: targetDay)
            ) ?? calendar.startOfDay(for: targetDay)
            return PlanBlock(
                projectID: block.projectID,
                title: block.title, details: block.details,
                plannedStart: start, plannedSeconds: block.plannedSeconds,
                kind: block.kind, flexibility: block.flexibility,
                behaviorPattern: block.behaviorPattern, lifeDirection: block.lifeDirection
            )
        }
        for copy in copies { context.insert(copy) }
        try context.save()
        return copies
    }

    /// Keep derivative, still-unstarted occurrences aligned with an edited or
    /// archived routine. Completed, skipped, moved, and in-progress history is
    /// preserved as the day was actually lived.
    public func reconcileFutureBlocks(for template: ScheduleTemplate, from date: Date = Date()) throws {
        // Habit blocks are explicit daily placements. Editing or pausing the
        // habit must never rewrite or remove those owner-authored decisions.
        guard !template.isBehaviorHabit else {
            if context.hasChanges { try context.save() }
            return
        }
        let start = calendar.startOfDay(for: date)
        let future = try context.fetch(FetchDescriptor<PlanBlock>()).filter {
            let occurrenceDay = $0.templateOccurrenceDay ?? $0.plannedStart
            return $0.templateID == template.id
                && occurrenceDay >= start
                && $0.state == .planned
                && !$0.isTemplateOverride
        }

        for block in future {
            let occurrenceDay = block.templateOccurrenceDay ?? block.plannedStart
            guard template.applies(to: occurrenceDay, calendar: calendar) else {
                context.delete(block)
                continue
            }
            let day = calendar.startOfDay(for: occurrenceDay)
            block.projectID = template.projectID
            block.title = template.title
            block.details = template.details
            block.plannedStart = calendar.date(
                byAdding: .minute,
                value: template.startMinutesFromMidnight,
                to: day
            ) ?? day
            block.plannedSeconds = template.plannedSeconds
            block.kind = template.kind
            block.flexibility = template.flexibility
            block.behaviorPattern = template.behaviorPattern
            block.lifeDirection = template.lifeDirection
            block.updatedAt = Date()
        }
        if context.hasChanges { try context.save() }
    }
}

#if !os(watchOS)
extension DayPlanService {
    /// Compare the persisted version to the millisecond timestamp returned by
    /// CloudKit. Never overwrite an entry that changed since the agent read it.
    private func agentVersionMatches(_ date: Date, expected: Date?) -> Bool {
        guard let expected else { return false }
        return abs(date.timeIntervalSince(expected)) < 0.001
    }

    func applyAgentTimeLog(_ command: AnchorDeviceCommand, now: Date, ledger: DayLedgerStore) throws -> [UUID] {
        let args = command.args
        guard let id = args.blockID else { throw AnchorCommandError.invalidArguments }
        let matches = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }))
        let creating = command.action == .createTimeLog
        let block: PlanBlock
        if creating {
            guard matches.isEmpty, try !ledger.hasActualIdentity(id) else { throw AnchorCommandError.stale }
            let start = args.startedAt!
            let finish = args.endedAt ?? now
            let duration = finish.timeIntervalSince(start)
            guard duration >= 0, duration < Double(Int.max) else { throw AnchorCommandError.invalidArguments }
            block = PlanBlock(id: id, projectID: args.projectID, title: args.title!.trimmingCharacters(in: .whitespacesAndNewlines),
                plannedStart: start, plannedSeconds: max(60, Int(duration)), kind: args.kind!)
            block.isUnplannedTimeLog = true
            context.insert(block)
        } else {
            guard matches.count == 1, let existing = matches.first else { throw AnchorCommandError.reference }
            guard agentVersionMatches(existing.updatedAt, expected: args.expectedUpdatedAt) else { throw AnchorCommandError.stale }
            guard existing.isUnplannedTimeLog, existing.sessionID == nil, existing.templateID == nil,
                  existing.externalEventKey == nil, existing.reminderExternalIdentifier == nil else { throw AnchorCommandError.protected }
            block = existing
        }
        if command.action == .deleteTimeLog {
            // A separately authored Review copy is an independent record.
            // Leave it intact, and don't delete unseen private reflections.
            guard block.recordedNotes.isEmpty, block.retainedRecordedNotes.isEmpty else { throw AnchorCommandError.protected }
            context.delete(block)
        } else {
            let start = args.startedAt!
            if let end = args.endedAt {
                guard end > start, end <= now.addingTimeInterval(60) else { throw AnchorCommandError.invalidArguments }
            } else {
                guard start <= now else { throw AnchorCommandError.invalidArguments }
            }
            let title = args.title!.trimmingCharacters(in: .whitespacesAndNewlines)
            let changedTitle = block.title != title
            block.title = title
            block.projectID = args.projectID
            block.kind = args.kind!
            block.recordManualTime(start: start, end: args.endedAt, updatedAt: now)
            if !creating, let end = args.endedAt {
                try ledger.stageLinkedTimeLog(id: id, title: title, titleChanged: changedTitle, start: start, end: end, context: context)
            }
        }
        try context.save()
        return [id]
    }

    func applyAgentBlock(_ command: AnchorDeviceCommand, now: Date,
                         linkedReminderMutation: LinkedReminderMutationHandler? = nil) throws -> [UUID] {
        let args = command.args
        guard let id = args.blockID else { throw AnchorCommandError.invalidArguments }
        let matches = try context.fetch(FetchDescriptor<PlanBlock>(predicate: #Predicate { $0.id == id }))
        if command.action == .createBlock {
            guard matches.isEmpty else { throw AnchorCommandError.stale }
            let block = PlanBlock(id: id, projectID: args.projectID,
                                  title: args.title!.trimmingCharacters(in: .whitespacesAndNewlines),
                                  plannedStart: args.plannedStart!, plannedSeconds: args.plannedSeconds!,
                                  kind: args.kind!, flexibility: args.flexibility!)
            context.insert(block)
        } else {
            guard matches.count == 1, let block = matches.first else { throw AnchorCommandError.reference }
            guard agentVersionMatches(block.updatedAt, expected: args.expectedUpdatedAt) else { throw AnchorCommandError.stale }
            guard block.stateRaw == PlanBlockState.planned.rawValue, block.sessionID == nil,
                  block.actualStartedAt == nil, block.actualEndedAt == nil,
                  block.templateID == nil, block.templateOccurrenceDay == nil, !block.isTemplateOverride,
                  !block.isUnplannedTimeLog, block.externalEventKey == nil else { throw AnchorCommandError.protected }
            if command.action == .deleteBlock {
                let history = try context.fetch(FetchDescriptor<DivergenceEvent>(predicate: #Predicate { $0.blockID == id }))
                guard history.isEmpty else { throw AnchorCommandError.protected }
                try prepareLinkedReminder(block, mutation: .delete, handler: linkedReminderMutation)
                context.delete(block)
            } else {
                try prepareLinkedReminder(block, mutation: .update, handler: linkedReminderMutation)
                // CloudKit returns millisecond precision. A title-only edit
                // must not create a replan event or round a native Date that
                // differs only below that precision.
                let startChanged = !agentVersionMatches(block.plannedStart, expected: args.plannedStart)
                let scheduleChanged = startChanged || block.plannedSeconds != args.plannedSeconds
                block.projectID = args.projectID
                block.title = args.title!.trimmingCharacters(in: .whitespacesAndNewlines)
                if startChanged { block.plannedStart = args.plannedStart! }
                block.plannedSeconds = args.plannedSeconds!
                block.kind = args.kind!
                block.flexibility = args.flexibility!
                block.updatedAt = now
                if scheduleChanged {
                    context.insert(DivergenceEvent(blockID: id, sessionID: nil, kind: .deliberateReplan,
                                                   evidence: .scheduleChange, note: "Block time or duration edited"))
                }
            }
        }
        try context.save()
        return [id]
    }

    /// A stale sync timestamp is not an active external link. When there is a
    /// link, the native export coordinator must resolve and validate it before
    /// the local transaction changes any product state.
    private func prepareLinkedReminder(_ block: PlanBlock, mutation: LinkedReminderMutation,
                                       handler: LinkedReminderMutationHandler?) throws {
        guard let link = block.reminderExternalIdentifier, !link.isEmpty else { return }
        guard let handler else { throw AnchorCommandError.protected }
        do { try handler(block.snapshot(), mutation) }
        catch RemindersSyncError.busy { throw AnchorCommandError.save }
        catch is RemindersSyncError { throw AnchorCommandError.protected }
    }

    func applyAgentTemplate(_ command: AnchorDeviceCommand, now: Date) throws -> [UUID] {
        let args = command.args
        guard let id = args.templateID else { throw AnchorCommandError.invalidArguments }
        let matches = try context.fetch(FetchDescriptor<ScheduleTemplate>(predicate: #Predicate { $0.id == id }))
        let blocks = try context.fetch(FetchDescriptor<PlanBlock>())
        if command.action == .createTemplate {
            guard matches.isEmpty else { throw AnchorCommandError.stale }
            let template = ScheduleTemplate(
                id: id, projectID: args.projectID,
                title: args.title!.trimmingCharacters(in: .whitespacesAndNewlines),
                createdAt: now, updatedAt: now,
                startMinutesFromMidnight: args.startMinutesFromMidnight!, plannedSeconds: args.plannedSeconds!,
                kind: args.kind!, flexibility: args.flexibility!, habitUsesSuggestedTime: false
            )
            template.weekdayMask = args.weekdayMask!
            context.insert(template)
            let before = Set(blocks.map(\.id))
            let day = args.day!
            guard calendar.startOfDay(for: day) >= calendar.startOfDay(for: now) else { throw AnchorCommandError.protected }
            let newIDs = try materialize(day: day).map(\.id).filter { !before.contains($0) }
            return [id] + newIDs
        }
        guard matches.count == 1, let template = matches.first else { throw AnchorCommandError.reference }
        guard agentVersionMatches(template.updatedAt, expected: args.expectedUpdatedAt) else { throw AnchorCommandError.stale }
        guard !template.isBehaviorHabit, !template.isArchived else { throw AnchorCommandError.protected }
        let from = args.from ?? now
        guard calendar.startOfDay(for: from) >= calendar.startOfDay(for: now) else { throw AnchorCommandError.protected }
        let start = calendar.startOfDay(for: from)
        let affected = blocks.filter {
            $0.templateID == id && $0.state == .planned && !$0.isTemplateOverride
                && ($0.templateOccurrenceDay ?? $0.plannedStart) >= start
        }
        // A derivative that is already linked to another service or execution
        // must be resolved in the native editor before changing its routine.
        guard affected.allSatisfy({ $0.stateRaw == PlanBlockState.planned.rawValue && $0.sessionID == nil
            && $0.actualStartedAt == nil && $0.actualEndedAt == nil && !$0.isUnplannedTimeLog
            && $0.externalEventKey == nil && $0.reminderExternalIdentifier == nil }) else { throw AnchorCommandError.protected }
        if command.action == .archiveTemplate {
            template.archivedAt = now
            template.updatedAt = now
        } else if command.action == .updateTemplate {
            template.projectID = args.projectID
            template.title = args.title!.trimmingCharacters(in: .whitespacesAndNewlines)
            template.startMinutesFromMidnight = args.startMinutesFromMidnight!
            template.plannedSeconds = args.plannedSeconds!
            template.weekdayMask = args.weekdayMask!
            template.kind = args.kind!
            template.flexibility = args.flexibility!
            template.updatedAt = now
        }
        try reconcileFutureBlocks(for: template, from: from)
        return [id] + affected.map(\.id)
    }
}
#endif
