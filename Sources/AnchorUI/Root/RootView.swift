// Mac and iPhone screens. The watch is a genuinely different shape — no
// file exporter, no pasteboard, no keyboard shortcuts — so it gets its own
// views in Watch/ rather than a pile of size guards in these.
#if !os(watchOS)
import AnchorCore
import CoreData
import EventKit
import Combine
import SwiftData
import SwiftUI

/// Focus opens on the current time slot or a single activity field.
public struct FocusScreen: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    private var calendarVisibility = CalendarBlockVisibility()
    @Query(sort: \PlanBlock.plannedStart) private var blocks: [PlanBlock]
    @Query(sort: \FocusSession.startedAt, order: .reverse) private var sessions: [FocusSession]
    @Query(sort: \Goal.createdAt, order: .reverse) private var goals: [Goal]
    @Query(sort: \Project.createdAt, order: .reverse) private var projects: [Project]
    @State private var minutes = 25
    @State private var notes = ""
    @State private var goalID: UUID?
    @State private var projectID: UUID?
    @State private var tagIDs: [String] = []
    @State private var detailsExpanded = false
    @State private var showsEditor = false
    @State private var checkInBlock: PlanBlock?
    @State private var checkInReadFailed = false
    @State private var previousCheckIn: PlannerCheckIn?
    @State private var previousCheckInAlternates: [PlannerCheckIn] = []
    private let controller: FocusController
    @State private var now = Date()
    @FocusState private var editingActivity: Bool
    @State private var activity = ""
    @State private var replacingID: UUID?
    @State private var recorded = Set<UUID>()
    @State private var loadError: String?

    public init(controller: FocusController) {
        self.controller = controller
    }

    public var body: some View {
        ZStack {
            theme.canvas.ignoresSafeArea()
            if controller.hasSession {
                RunningSessionView(controller: controller, nextBlock: nextAppointment)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.md) {
                        let slot = scheduledBlock
                        DoodleScene("FocusDoodle",
                                    eyebrow: slot == nil ? nil : "Scheduled now",
                                    title: slot?.title ?? "Open time",
                                    message: slot.map { timeRange($0) } ?? "What would you like to focus on?",
                                    compact: true)
                        Card {
                            VStack(alignment: .leading, spacing: Space.md) {
                                if let block = slot, replacingID != block.id {
                                    GoalBadge(block.title)
                                    Button("Start focusing") { start(block) }
                                        .buttonStyle(PrimaryButtonStyle())
                                    Button("Do something else") {
                                        replacingID = block.id
                                        editingActivity = true
                                    }
                                        .buttonStyle(.plain)
                                } else {
                                    if replacingID != nil && slot == nil {
                                        Text("That time slot has ended.")
                                            .font(.subheadline)
                                            .foregroundStyle(theme.textSecondary)
                                    }
                                    TextField("Add an activity", text: $activity, prompt: Text("Add an activity").foregroundColor(theme.textSecondary))
                                        .textFieldStyle(.plain)
                                        .font(.title3.weight(.medium))
                                        .focused($editingActivity)
                                        .padding(.horizontal, Space.md)
                                        .frame(minHeight: 54)
                                        .background(theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.md))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: Radius.md)
                                                .strokeBorder(editingActivity ? theme.textSecondary : theme.hairline)
                                                .allowsHitTesting(false)
                                        }
                                        .submitLabel(.go)
                                        .onSubmit { startActivity(expectedSlot: slot?.id) }
                                    if !trimmedActivity.isEmpty { GoalBadge(trimmedActivity) }
                                    if slot == nil {
                                        sessionOptions
                                    }
                                    HStack(spacing: Space.md) {
                                        Button(replacingID != nil && slot == nil ? "Start unplanned session" : "Start focusing") {
                                            startActivity(expectedSlot: slot?.id)
                                        }
                                            .buttonStyle(PrimaryButtonStyle())
                                            .disabled(trimmedActivity.isEmpty && (slot != nil || selectedGoal == nil))
                                        if replacingID != nil {
                                            Button("Cancel") {
                                                activity = ""
                                                replacingID = nil
                                            }
                                                .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        if let next = nextAppointment {
                            HStack(spacing: Space.md) {
                                Image(systemName: "calendar").font(.title2)
                                    .foregroundStyle(theme.textSecondary)
                                    .frame(width: 44, height: 44)
                                    .background(theme.surfaceRaised, in: Circle())
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: Space.xxs) {
                                    Text("Up next").font(AnchorTypography.label).foregroundStyle(theme.textSecondary)
                                    Text(next.title).font(AnchorTypography.sectionTitle)
                                    Text(next.plannedStart.formatted(date: Calendar.current.isDateInToday(next.plannedStart) ? .omitted : .abbreviated, time: .shortened))
                                        .font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
                                }
                            }
                            .padding(.vertical, Space.xs)
                        }
                        Button("Add to schedule", systemImage: "calendar.badge.plus") { showsEditor = true }
                            .buttonStyle(QuietButtonStyle(expands: false))
                        if let last = lastFinishedBlock {
                            Button("Check in on " + last.title, systemImage: "checkmark.circle") {
                                do {
                                    guard let store = context.plannerCheckInStore else { throw CocoaError(.fileReadUnknown) }
                                    let result = try store.load()
                                    previousCheckIn = result.records[last.id]
                                    previousCheckInAlternates = result.legacyAlternates.filter { $0.id == last.id }
                                    checkInBlock = last
                                } catch { checkInReadFailed = true }
                            }
                            .buttonStyle(.plain)
                        }
                        if let message = loadError ?? controller.lastError {
                            Label(message, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(theme.negative)
                        }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(Space.lg)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                now = Date()
                refreshSchedule()
                let boundary = blocks.flatMap { [$0.plannedStart, $0.plannedEnd] }.filter { $0 > now }.min()
                let interval = min(30, boundary?.timeIntervalSinceNow ?? 30)
                try? await Task.sleep(for: .seconds(max(0.05, interval)))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .actualEntriesChanged)) { _ in reloadRecordedEntries() }
        .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange).receive(on: RunLoop.main)) { _ in reloadRecordedEntries() }
        .sheet(isPresented: Binding(
            get: { controller.isCapturing },
            set: { controller.isCapturing = $0 }
        )) {
            CaptureSheet(controller: controller)
                .anchorTheme()
        }
        .alert("Couldn’t open this check-in", isPresented: $checkInReadFailed) {
            Button("OK") {}
        } message: {
            Text("Check that Anchor can access its local planner store and try again.")
        }
        .sheet(isPresented: $showsEditor) {
            PlanBlockEditor(initialDay: Date()) { refreshSchedule() }.anchorTheme()
        }
        .sheet(item: $checkInBlock) { block in
            PlannerCheckInSheet(entry: PlannerCheckIn(block: block), previous: previousCheckIn,
                                alternates: previousCheckInAlternates, onSave: context.savePlannerCheckIn).anchorTheme()
        }
        .onChange(of: controller.session?.id) { refreshSchedule() }
    }

    private func timeRange(_ block: PlanBlock) -> String {
        block.plannedStart.formatted(date: .omitted, time: .shortened) + " – " + block.plannedEnd.formatted(date: .omitted, time: .shortened)
    }

    private var lastFinishedBlock: PlanBlock? {
        guard let session = sessions.first(where: { $0.startedAt <= now }), session.state == .finished,
              let end = session.endedAt, Calendar.current.isDateInToday(end) else { return nil }
        return calendarVisibility.filter(blocks).first { $0.sessionID == session.id }
    }

    private var sessionOptions: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack {
                Label("Duration", systemImage: "timer").font(AnchorTypography.detail)
                Spacer(minLength: Space.xs)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.xxs) {
                        ForEach([15, 25, 45, 60], id: \.self) { duration in
                            Button {
                                minutes = duration
                            } label: {
                                Text("\(duration)").font(AnchorTypography.control.monospacedDigit())
                                    .frame(minWidth: 44, minHeight: 40)
                                    .foregroundStyle(minutes == duration ? theme.onAccent : theme.textPrimary)
                                    .background(minutes == duration ? theme.accent : theme.surfaceRaised, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(duration) minutes")
                            .accessibilityAddTraits(minutes == duration ? .isSelected : [])
                        }
                    }
                    .fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                Picker("Duration", selection: $minutes) {
                    ForEach(Array(stride(from: 5, through: 180, by: 5)), id: \.self) { value in
                        Text("\(value) min").tag(value)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            Divider()
            DisclosureGroup("Session details", isExpanded: $detailsExpanded) {
                VStack(alignment: .leading, spacing: Space.md) {
                    Picker("Goal", selection: $goalID) {
                        Text("No goal").tag(nil as UUID?)
                        ForEach(goals.filter { !$0.isArchived }) { goal in
                            Text(goal.title).tag(Optional(goal.id))
                        }
                    }
                    ProjectPicker(selectedID: $projectID)
                    SavedTagPicker(selectedIDs: $tagIDs)
                    TextField("Session notes", text: $notes, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                }
                .padding(.vertical, Space.sm)
            }
            .tint(theme.textSecondary)
        }
    }

    private var selectedGoal: Goal? { goals.first { $0.id == goalID && !$0.isArchived } }

    private var trimmedActivity: String {
        activity.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func startActivity(expectedSlot: UUID?) {
        guard !controller.hasSession, !trimmedActivity.isEmpty || (expectedSlot == nil && selectedGoal != nil) else { return }
        now = Date()
        let current = scheduledBlock
        guard current?.id == expectedSlot else { return }
        if let block = current, replacingID == block.id {
            start(block, intent: trimmedActivity)
        } else if controller.start(goal: selectedGoal,
                                   intent: trimmedActivity, minutes: minutes,
                                   project: projects.first { $0.id == projectID && !$0.isArchived },
                                   notes: notes, tagIDStrings: tagIDs) != nil {
            clearDraft()
        }
    }

    private var nextAppointment: PlanBlock? {
        let visible = calendarVisibility.filter(blocks).filter { $0.sessionID == nil || $0.sessionID != controller.session?.id }
        let next = ScheduledFocusResolver().nextAppointment(from: visible.map { $0.snapshot() }, recorded: recorded, now: now)
        return visible.first { $0.id == next?.id }
    }

    private var scheduledBlock: PlanBlock? {
        let visible = calendarVisibility.filter(blocks)
        let current = ScheduledFocusResolver().nextBlock(from: visible.map { $0.snapshot() }, recorded: recorded, now: now, currentOnly: true)
        return visible.first { $0.id == current?.id }
    }

    private func refreshSchedule() {
        do {
            _ = try DayPlanService(context: context).materialize(day: now)
            reconcileLinkedSessions()
            reloadRecordedEntries()
        } catch {
            loadError = "Anchor could not refresh today’s schedule."
        }
    }

    private func reloadRecordedEntries() {
        do {
            if let url = context.plannerSidecarURL {
                let store = DayLedgerStore(storeURL: url, container: context.plannerModelContainer)
                recorded = Set(try store.load().entries.compactMap(\.sourcePlanID))
            }
            loadError = nil
        } catch {
            loadError = "Anchor could not refresh today’s schedule."
        }
    }

    private func reconcileLinkedSessions() {
        for block in blocks {
            guard let sessionID = block.sessionID,
                  let session = sessions.first(where: { $0.id == sessionID }) else { continue }
            block.actualStartedAt = session.startedAt
            if session.state == .finished {
                block.actualEndedAt = session.endedAt
                block.state = .completed
            } else {
                block.state = .inProgress
            }
        }
        if context.hasChanges { try? context.save() }
    }

    private func start(_ block: PlanBlock, intent: String? = nil) {
        guard !controller.hasSession, block.plannedStart <= Date(), Date() < block.plannedEnd else {
            now = Date()
            return
        }
        do {
            try PlanBlockFocusStarter.start(
                block,
                intent: intent,
                controller: controller,
                context: context
            )
            loadError = nil
        } catch {
            loadError = controller.lastError ?? "Anchor could not start this planned session. Please try again."
            return
        }
        clearDraft()
    }

    private func clearDraft() {
        replacingID = nil
        activity = ""
        notes = ""
        goalID = nil
        projectID = nil
        tagIDs = []
        detailsExpanded = false
    }
}

/// The one schedule-to-timer handoff used by both the main Focus surface and
/// the Mac mini timer. Keeping the link in one place prevents a quick menu-bar
/// start from becoming an unplanned session in the evening review.
@MainActor
enum PlanBlockFocusStarter {
    enum StartFailure: Error { case persistence }

    static func start(
        _ block: PlanBlock,
        intent: String? = nil,
        minutes: Int? = nil,
        controller: FocusController,
        context: ModelContext
    ) throws {
        let resolvedIntent = intent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? block.title
        guard !resolvedIntent.isEmpty else { return }
        let project = try context.fetch(FetchDescriptor<Project>()).first { $0.id == block.projectID }

        guard controller.start(
            goal: nil,
            intent: resolvedIntent,
            minutes: minutes ?? max(1, Int(ceil(Double(block.plannedSeconds) / 60))),
            project: project,
            notes: block.recordedNotes,
            planBlock: block
        ) != nil else { throw StartFailure.persistence }
    }
}

/// Primary destinations shared by the Mac and iPhone shells.
public enum AnchorTab: String, CaseIterable, Identifiable, Sendable {
    case focus, today, schedule, checklist, goals, history

    static let destinations: [AnchorTab] = [.today, .schedule, .focus, .checklist, .goals, .history]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .focus: "Focus"
        case .today: "Today"
        case .schedule: "Schedule"
        case .checklist: "Checklist"
        case .goals: "Goals"
        case .history: "Analysis"
        }
    }

    public var symbolName: String {
        switch self {
        case .focus: "scope"
        case .today: "sun.max"
        case .schedule: "calendar"
        case .checklist: "checklist"
        case .goals: "target"
        case .history: "chart.bar.xaxis"
        }
    }

    public static func demoValue(_ rawValue: String) -> AnchorTab? {
        switch rawValue {
        case "day": .schedule
        case "analysis", "log", "insights", "habits": .history
        case "settings": .today
        default: AnchorTab(rawValue: rawValue)
        }
    }
}

/// The app shell.
///
/// An authored responsive rail on the Mac and native tabs on the phone, over
/// one shared set of screens.
enum OnboardingGate {
    static func shouldPresent(
        replayRequested: Bool,
        skipsAutomaticOnboarding: Bool,
        forcesOnboarding: Bool,
        forcedOnboardingFinished: Bool,
        hasCompletedCurrentOnboarding: Bool
    ) -> Bool {
        if replayRequested { return true }
        if skipsAutomaticOnboarding { return false }
        if forcesOnboarding { return !forcedOnboardingFinished }
        return !hasCompletedCurrentOnboarding
    }
}

public struct RootView: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @Query(sort: \FocusSession.startedAt, order: .reverse) private var sessions: [FocusSession]
    @Query(sort: \ScheduleTemplate.createdAt) private var reminderTemplates: [ScheduleTemplate]
    @Query(sort: \PlanBlock.plannedStart) private var planBlocks: [PlanBlock]
    @AppStorage(RemindersSyncCoordinator.enabledKey) private var remindersEnabled = false
    @AppStorage(RemindersSyncCoordinator.listIDKey) private var remindersList = ""
    @AppStorage(RemindersSyncCoordinator.exportDetailsKey) private var includeReminderDetails = false
    @StateObject private var remindersCoordinator: RemindersSyncCoordinator
    @StateObject private var calendarCoordinator = CalendarSyncCoordinator()
    // The product tour changed materially with the schedule/habit overhaul.
    // A versioned key ensures existing owners see this tour once as well.
    @AppStorage("anchor.product-tour.seen.v4") private var unifiedOnboardingSeen = false
    private var calendarVisibility = CalendarBlockVisibility()
    @AppStorage(PlannerStartReminder.leadKey) private var localReminderLead = PlannerStartReminder.defaultLead
    @State private var goalSuggestions = GoalSuggestions()
    @Query(QuarterGoals.descriptor) private var goalRecords: [AnchorContinuityRecord]
    @Query(PlannerContinuityPreferences.descriptor) private var plannerPreferences: [AnchorContinuityRecord]
    private var reminderLead: Int {
        PlannerContinuityPreferences.value(.plannerReminderLeadMinutes, in: plannerPreferences).flatMap { Int(exactly: $0) } ?? localReminderLead
    }
    private let notifier: SystemSessionCompletionNotifier?
    private let controller: FocusController
    private let storeKind: AnchorStore.StoreKind
    @Bindable private var navigation: AnchorNavigationModel
    @State private var plannerDay = Date()
    @State private var checklistTextDrafts: [ChecklistEntryDraftKey: String] = [:]
    @State private var lastCalendarDay = Date()
    @State private var forcedOnboardingFinished = false
    @State private var presentsOnboarding = false

    public init(
        controller: FocusController,
        storeKind: AnchorStore.StoreKind = .persistent,
        navigation: AnchorNavigationModel,
        notifier: SystemSessionCompletionNotifier? = nil,
        remindersCoordinator: RemindersSyncCoordinator = RemindersSyncCoordinator()
    ) {
        self.notifier = notifier
        self.controller = controller
        self.storeKind = storeKind
        _navigation = Bindable(wrappedValue: navigation)
        _remindersCoordinator = StateObject(wrappedValue: remindersCoordinator)
    }

    public var body: some View {
        Group {
            if shouldPresentOnboarding {
                onboarding
            } else {
                appShell
            }
        }
        .environment(\.goalSuggestions, goalSuggestions)
        .environment(\.quarterGoals, QuarterGoals(records: goalRecords))
        .safeAreaInset(edge: .top) {
            if let warning = AnchorStore.privateNoteStorageWarning {
                Text(warning).font(.caption).padding().accessibilityIdentifier("anchor.private-notes.storage-warning")
            }
        }
        .onChange(of: reminderUpdate, initial: true) { _, update in
            reconcileStartReminders(update)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            #if os(macOS)
            reconcileStartReminders(reminderUpdate)
            #else
            // Refill the operating system’s finite queue as earlier reminders fire.
            while !Task.isCancelled {
                reconcileStartReminders(reminderUpdate)
                try? await Task.sleep(for: .seconds(60))
            }
            #endif
        }
        .onChange(of: activeSessionSignature, initial: true) {
            controller.synchronizeActiveSessionFromStore()
        }
        .onChange(of: remindersEnabled) { if remindersEnabled { syncReminders() } }
        .onChange(of: remindersList) { syncReminders() }
        .onChange(of: includeReminderDetails) { syncReminders() }
        .onChange(of: planSignature) {
            syncExternal()
        }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)) { _ in
            guard scenePhase == .active else { return }
            Task {
                await calendarCoordinator.syncApple(context: context)
                if navigation.selectedTab == .schedule, !Calendar.current.isDateInToday(plannerDay),
                   let interval = Calendar.current.dateInterval(of: .day, for: plannerDay) {
                    await calendarCoordinator.syncApple(context: context, window: interval)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            updateCalendarDay()
            Task { await calendarCoordinator.syncApple(context: context) }
        }
        .onChange(of: scenePhase, initial: true) {
            guard scenePhase == .active else { return }
            updateCalendarDay()
            if controller.isCapturing { navigation.select(.focus) }
            controller.synchronizeActiveSessionFromStore()
            syncExternal()
        }
    }

    private func updateCalendarDay() {
        let now = Date()
        guard !Calendar.current.isDate(now, inSameDayAs: lastCalendarDay) else { return }
        if Calendar.current.isDate(plannerDay, inSameDayAs: lastCalendarDay) { plannerDay = now }
        lastCalendarDay = now
    }

    private var reminderUpdate: PlannerReminderUpdate {
        guard reminderLead >= 0 else { return PlannerReminderUpdate(entries: [], leadMinutes: reminderLead) }
        let entries = PlannerStartReminder.upcoming(blocks: calendarVisibility.filter(planBlocks), templates: reminderTemplates, removed: calendarVisibility.removedKeys)
        return PlannerReminderUpdate(entries: entries, leadMinutes: reminderLead)
    }

    private func reconcileStartReminders(_ update: PlannerReminderUpdate) {
        guard storeKind != .inMemory, !CloudKitSchemaSeed.isRequested,
              PlannerStartReminder.allowsSystemScheduling() else { return }
        notifier?.reconcileStartReminders(update, canRequestPermission: scenePhase == .active)
    }

    private func syncReminders() {
        Task { await remindersCoordinator.sync(context: context, blocks: calendarVisibility.filter(planBlocks)) }
    }

    private func syncExternal() {
        let blocks = calendarVisibility.filter(planBlocks)
        Task {
            await remindersCoordinator.sync(context: context, blocks: blocks)
            await calendarCoordinator.sync(context: context, blocks: blocks)
        }
    }

    private var planSignature: [String] {
        planBlocks.map {
            "\($0.id.uuidString):\($0.updatedAt.timeIntervalSince1970):\($0.stateRaw):\($0.reminderExternalIdentifier ?? "-")"
        }
    }

    private var activeSessionSignature: [String] {
        sessions
            .filter(\.isActive)
            .map { "\($0.id.uuidString):\($0.stateRaw):\($0.runningSince?.timeIntervalSince1970 ?? 0)" }
    }

    @ViewBuilder
    private var appShell: some View {
        Group {
        #if os(macOS)
        MacAppShell(
            selection: Binding(
                get: { navigation.selectedTab },
                set: { newValue in
                    navigation.select(newValue)
                }
            ),
            controller: controller,
            isSettingsSelected: navigation.showsSettings,
            onSettings: { navigation.showSettings() }
        ) {
            if navigation.showsSettings {
                SettingsScreen(storeKind: storeKind, onShowOnboarding: showOnboarding, remindersCoordinator: remindersCoordinator, calendarCoordinator: calendarCoordinator)
            } else {
                screen(for: navigation.selectedTab)
            }
        }
        .tint(theme.accent)
        #else
        TabView(selection: $navigation.selectedTab) {
            ForEach(AnchorTab.destinations) { item in
                NavigationStack {
                    screen(for: item)
                        .navigationTitle(item.label)
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button { navigation.showSettings() } label: {
                                    Label("settings", systemImage: "gearshape")
                                }
                                .accessibilityIdentifier("anchor.toolbar.settings")
                                .help("Open Settings")
                            }
                        }
                        .navigationDestination(isPresented: $navigation.showsSettings) {
                            SettingsScreen(storeKind: storeKind, onShowOnboarding: showOnboarding, remindersCoordinator: remindersCoordinator, calendarCoordinator: calendarCoordinator)
                                .navigationTitle("Settings")
                                .toolbar(.hidden, for: .tabBar)
                        }
                }
                .tabItem { Label(item.label, systemImage: item.symbolName)
                    .accessibilityLabel(item.label) }
                .tag(item)
            }
        }
        .tint(theme.accent)
        #endif
        }
        .onChange(of: controller.isCapturing) { _, capturing in
            if capturing && scenePhase == .active { navigation.select(.focus) }
        }
    }

    private var onboarding: some View {
        AnchorOnboardingView(isExistingOwnerOrientation: !sessions.isEmpty) {
            finishOnboarding()
        } onOpenApp: {
            finishOnboarding()
        }
    }

    private func showOnboarding() {
        navigation.showsSettings = false
        presentsOnboarding = true
    }

    private var shouldPresentOnboarding: Bool {
        OnboardingGate.shouldPresent(
            replayRequested: presentsOnboarding,
            skipsAutomaticOnboarding: shouldSkipOnboarding,
            forcesOnboarding: shouldForceOnboarding,
            forcedOnboardingFinished: forcedOnboardingFinished,
            hasCompletedCurrentOnboarding: unifiedOnboardingSeen
        )
    }

    private func finishOnboarding() {
        if !shouldForceOnboarding {
            unifiedOnboardingSeen = true
        }
        forcedOnboardingFinished = true
        presentsOnboarding = false
        navigation.select(.today)
    }

    private var shouldForceOnboarding: Bool {
        ProcessInfo.processInfo.environment["ANCHOR_ONBOARDING_DEMO"] == "1"
    }

    private var shouldSkipOnboarding: Bool {
        ProcessInfo.processInfo.environment["ANCHOR_ONBOARDING_SKIP"] == "1"
    }

    @ViewBuilder
    private func screen(for tab: AnchorTab) -> some View {
        Group {
            switch tab {
            case .focus: FocusScreen(controller: controller)
            case .today:
                TodayScreen {
                    plannerDay = Date()
                    navigation.select(.schedule)
                } onOpenChecklist: {
                    navigation.select(.checklist)
                }
            case .schedule:
                PlanScreen(controller: controller, calendarCoordinator: calendarCoordinator, day: $plannerDay) {
                    navigation.select(.focus)
                }
            case .checklist: DailyChecklistScreen(textDrafts: $checklistTextDrafts)
            case .goals: GoalsScreen()
            case .history: AnalyticsScreen()
            }
        }
    }
}
#endif
