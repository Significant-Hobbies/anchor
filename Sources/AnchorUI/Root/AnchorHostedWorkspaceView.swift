#if !os(watchOS)
import AnchorCore
import CloudKit
import Combine
import EventKit
import SwiftData
import SwiftUI

private struct HostedReplicaModeKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var anchorHostedReplicaMode: Bool {
        get { self[HostedReplicaModeKey.self] }
        set { self[HostedReplicaModeKey.self] = newValue }
    }
}

private struct HostedMigrationRequestKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}
extension EnvironmentValues {
    var anchorHostedMigrationRequest: (@MainActor @Sendable () -> Void)? {
        get { self[HostedMigrationRequestKey.self] }
        set { self[HostedMigrationRequestKey.self] = newValue }
    }
}
extension View {
    public func anchorHostedMigrationRequest(_ request: @escaping @MainActor @Sendable () -> Void) -> some View {
        environment(\.anchorHostedMigrationRequest, request)
    }
}

/// Existing product cards, typography, and planner/history views are shared.
/// The hosted timer derives its display from imported wall-clock facts and
/// offers only server-supported semantic commands.
public struct AnchorHostedWorkspaceView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var workspace: AnchorHostedNativeWorkspace
    let onDirectRestore: () -> Void
    @State private var tab: AnchorTab = .today
    @State private var openingSettings = false
    @State private var ticket = ""
    @State private var showAbort = false
    @State private var showRevoke = false
    @State private var showAuthorizeMcp = false
    @State private var authorizationEpoch = ""
    @State private var authorizationRevision: Int64 = -1
    @State private var showActivation = false
    @State private var showConflictRecovery = false
    public init(workspace: AnchorHostedNativeWorkspace, onDirectRestore: @escaping () -> Void) {
        self.workspace = workspace
        self.onDirectRestore = onDirectRestore
    }
    public var body: some View {
        workspaceContent.task(id: scenePhase) {
            guard scenePhase == .active else { return }
            #if os(macOS)
            await workspace.checkPlannerAccess(onActivation: true)
            #else
            if workspace.status != .ready { await workspace.restore() }
            #endif
            while !Task.isCancelled {
                do { try await Task.sleep(for: workspace.foregroundPollDelay) } catch { return }
                #if os(macOS)
                await workspace.checkPlannerAccess(onActivation: false)
                #else
                if !Task.isCancelled { await workspace.checkHostedInForeground() }
                #endif
            }
        }.onChange(of: scenePhase) { _, phase in if phase == .background { workspace.suspend() } }.onReceive(
            NotificationCenter.default.publisher(for: .CKAccountChanged)
        ) { _ in Task { await workspace.appleAccountChanged(reconnect: scenePhase == .active) } }.confirmationDialog(
            "Activate the verified hosted journal?", isPresented: $showActivation, titleVisibility: .visible
        ) {
            Button("Activate") { Task { await workspace.activate(confirmed: true) } }
        } message: {
            Text(
                "This selects the hosted planner and history as your current authority. Your original private iCloud source is retained. Private annotations stay in private iCloud."
            )
        }.confirmationDialog("Cancel this unactivated migration?", isPresented: $showAbort, titleVisibility: .visible) {
            Button("Cancel migration", role: .destructive) { Task { await workspace.abortMigration(confirmed: true) } }
        } message: {
            Text("Anchor must verify that the hosted authority was cancelled before reopening the original journal.")
        }.confirmationDialog("Revoke this device's hosted access?", isPresented: $showRevoke, titleVisibility: .visible)
        {
            Button("Revoke this device", role: .destructive) { Task { await workspace.revokeDevice(confirmed: true) } }
        } message: {
            Text("Other enrolled devices keep their access.")
        }.confirmationDialog("Allow ChatGPT to access your hosted journal?", isPresented: $showAuthorizeMcp, titleVisibility: .visible) {
            Button("Authorize ChatGPT") {
                let epoch = authorizationEpoch
                let revision = authorizationRevision
                Task { await workspace.authorizeMcp(expectedEpoch: epoch, expectedConsentRevision: revision, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("ChatGPT can read and edit your hosted planner and history. Private notes remain in your private iCloud.")
        }.alert("Reload the current hosted journal?", isPresented: $showConflictRecovery) {
            Button("Cancel", role: .cancel) {}
            Button("Reload") { Task { await workspace.recoverRejectedLocalDraft(confirmed: true) } }
        } message: {
            Text(
                "Anchor retains this device’s unsynced draft and private notes. The new replica will show the changes accepted by the hosted journal."
            )
        }
    }

    @ViewBuilder private var workspaceContent: some View {
        Group {
            if let container = workspace.container, workspace.status == .ready {
                HostedJournalContent(workspace: workspace, tab: $tab, settings: $openingSettings, onRevoke: { showRevoke = true }, onAuthorizeMcp: {
                    guard let authority = workspace.authority, !authority.mcpAllowed else { return }
                    authorizationEpoch = authority.epoch
                    authorizationRevision = authority.consentRevision
                    showAuthorizeMcp = true
                }).modelContainer(container)
                    .anchorAppearance().environment(\.anchorHostedReplicaMode, true)
            } else {
                #if os(macOS)
                if workspace.status == .checking || workspace.isReconnecting || (workspace.status == .bootstrapping && workspace.isBusy) {
                    MacAppShell(selection: $tab, controller: nil, isSettingsSelected: openingSettings,
                                onSettings: { openingSettings.toggle() }) {
                        VStack(alignment: .leading, spacing: Space.md) {
                            HStack {
                                Text(tab.label).font(AnchorTypography.pageTitle)
                                ProgressView().controlSize(.small)
                            }
                            if workspace.isReconnecting {
                                Text("Reconnecting…").foregroundStyle(.secondary)
                                Button("Try again") { Task { await workspace.restore() } }
                                    .disabled(workspace.isBusy)
                            }
                            Spacer()
                        }.padding(Space.lg).frame(maxWidth: .infinity, alignment: .leading)
                    }.anchorAppearance()
                } else if workspace.status == .suspended {
                    MacAppShell(selection: $tab, controller: nil, isSettingsSelected: openingSettings, onSettings: { openingSettings.toggle() }) {
                        statusContent
                    }.anchorAppearance()
                } else {
                    statusContent
                }
                #else
                statusContent
                #endif
            }
        }
    }

    private var statusContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                Text(workspace.status == .suspended ? "Planner unavailable" : "Hosted Anchor journal")
                    .font(AnchorTypography.pageTitle)
                Text(workspace.message).foregroundStyle(.secondary)
                if workspace.isBusy { ProgressView() }
                switch workspace.status {
                case .needsEnrollment:
                    Text(
                        "Use an enrollment code from Anchor in ChatGPT. Your planner and history will sync through the hosted journal. Private notes continue through your private iCloud."
                    ).font(.subheadline).foregroundStyle(.secondary)
                    SecureField("Enrollment code", text: $ticket).textContentType(.oneTimeCode)
                    Button("Connect this device") {
                        let code = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
                        ticket = ""
                        Task { await workspace.enroll(ticket: code, confirmed: true) }
                    }.buttonStyle(.borderedProminent).disabled(
                        ticket.trimmingCharacters(in: .whitespacesAndNewlines).count != 64)
                case .staging:
                    if workspace.snapshotCount > 0 {
                        ProgressView(value: Double(workspace.stagedCount), total: Double(workspace.snapshotCount))
                        Text("\(workspace.stagedCount) of \(workspace.snapshotCount) records staged").font(.caption)
                    }
                    if workspace.canActivate {
                        Button("Activate hosted journal") { showActivation = true }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Stage and verify journal") { Task { await workspace.stage() } }.buttonStyle(
                            .borderedProminent)
                    }
                    Button("Cancel migration", role: .destructive) { showAbort = true }
                case .suspended:
                    if let draft = workspace.rejectedLocalDraft {
                        Text("Your unsynced edits and private annotations are preserved on this device.").font(
                            .subheadline
                        ).foregroundStyle(.secondary)
                        ShareLink(item: draft) {
                            Label("Keep a copy of unsynced edits", systemImage: "square.and.arrow.up")
                        }.buttonStyle(.borderedProminent)
                        Button("Reload hosted journal") { showConflictRecovery = true }
                    } else {
                        Button("Reconnect") { Task { await workspace.restore() } }.buttonStyle(.borderedProminent)
                        Button("Forget revoked device") { Task { await workspace.clearRetiredDevice(confirmed: true) } }
                        if workspace.authority?.state == .staging {
                            Button("Cancel unactivated migration", role: .destructive) { showAbort = true }
                        }
                    }
                case .bootstrapping, .checking:
                    Button("Try again") { Task { await workspace.restore() } }.buttonStyle(.bordered)
                case .directRestored:
                    Button("Return to private iCloud") { onDirectRestore() }.buttonStyle(.borderedProminent)
                case .ready: EmptyView()
                }
            }.padding(Space.lg).frame(maxWidth: 520, alignment: .leading).frame(maxWidth: .infinity)
        }.disabled(workspace.isBusy)
    }
}

private struct HostedJournalContent: View {
    @Environment(\.modelContext) private var context
    @Environment(\.anchorTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(RemindersSyncCoordinator.enabledKey) private var remindersEnabled = false
    @AppStorage(RemindersSyncCoordinator.listIDKey) private var remindersList = ""
    @StateObject private var remindersCoordinator: RemindersSyncCoordinator
    @State private var remindersRefreshRevision = UUID()
    @State private var remindersAccountSuspended = false
    @State private var showReminders = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    let workspace: AnchorHostedNativeWorkspace
    let onRevoke: () -> Void
    let onAuthorizeMcp: () -> Void
    @Query(QuarterGoals.descriptor) private var quarterRecords: [AnchorContinuityRecord]
    @State private var goalSuggestions = GoalSuggestions()
    @Binding var tab: AnchorTab
    @State private var checklistDrafts: [ChecklistEntryDraftKey: String] = [:]
    @State private var showMetadata = false
    @State private var showBehavior = false
    @State private var showPrivateHistory = false
    @StateObject private var calendar: CalendarSyncCoordinator
    @State private var showRoutines = false
    @State private var showCalendars = false
    init(workspace: AnchorHostedNativeWorkspace, tab: Binding<AnchorTab>, settings: Binding<Bool>, onRevoke: @escaping () -> Void, onAuthorizeMcp: @escaping () -> Void) {
        self.workspace = workspace
        _tab = tab
        _showingSettings = settings
        self.onRevoke = onRevoke
        self.onAuthorizeMcp = onAuthorizeMcp
        let defaults = RemindersSyncCoordinator.hostedOverlayPreferences
        _remindersEnabled = AppStorage(wrappedValue: false, RemindersSyncCoordinator.enabledKey, store: defaults)
        _remindersList = AppStorage(wrappedValue: "", RemindersSyncCoordinator.listIDKey, store: defaults)
        _remindersCoordinator = StateObject(wrappedValue: RemindersSyncCoordinator.hostedOverlay(defaults: defaults))
        _calendar = StateObject(wrappedValue: CalendarSyncCoordinator(hosted: workspace))
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["ANCHOR_HOSTED_FIXTURE"] == "1", environment["ANCHOR_HOSTED_CALENDAR_FIXTURE"] == "1",
           environment["ANCHOR_HOSTED_CALENDAR_SETTINGS_FIXTURE"] == "1" {
            _showCalendars = State(initialValue: true)
        }
        #endif
    }

    @Binding var showingSettings: Bool
    private func openSetting(_ show: @escaping () -> Void) {
        showingSettings = false
        DispatchQueue.main.async { show() }
    }

    @ViewBuilder private var settingsActions: some View {
        Button("Projects & tags") { openSetting { showMetadata = true } }
        Button("Patterns & replacements") { openSetting { showBehavior = true } }
        Button("Private note history") { openSetting { showPrivateHistory = true } }
        Button("Apple Reminders") { openSetting { showReminders = true } }.disabled(remindersAccountSuspended)
        Button("Calendars") { openSetting { showCalendars = true } }.accessibilityIdentifier("anchor.hosted.calendars")

        if workspace.authority?.mcpAllowed == false {
            Button("Authorize ChatGPT access", action: { openSetting(onAuthorizeMcp) }).disabled(workspace.blocksJournalInteraction)
        }
        Button("Revoke this device", role: .destructive, action: { openSetting(onRevoke) })
    }

    private var destination: some View {
        Group {
            switch tab {
            case .today:
                VStack(spacing: 0) {
                    #if os(iOS)
                    HostedCalendarPreview(events: calendar.preview(day: Date())).padding(.horizontal, Space.md)
                    #endif
                    TodayScreen(coordinator: remindersCoordinator, enabled: remindersEnabled,
                                suspended: remindersAccountSuspended || workspace.status != .ready,
                                drafts: $checklistDrafts, previews: calendar.preview(day: Date()),
                                imported: workspace.calendarBlockIDs,
                                onSync: { remindersRefreshRevision = UUID() },
                                onConnect: { showReminders = true }, onOpenSchedule: { tab = .schedule },
                                openHabits: { showRoutines = true; tab = .schedule }) {
                        HostedLogicalFocus(workspace: workspace)
                    }
                }
            case .schedule: HostedPlanner(workspace: workspace, calendar: calendar, showRoutines: $showRoutines, onCalendars: { showCalendars = true }, onOpenFocus: { tab = .today })
            case .history: AnalyticsScreen()
            case .goals: GoalsScreen()
            }
        }.disabled(workspace.blocksJournalInteraction)
    }

    var body: some View {
        Group {
            #if os(macOS)
            MacAppShell(selection: $tab, controller: nil, isSettingsSelected: showingSettings, onSettings: { showingSettings.toggle() }) {
                VStack(spacing: 0) {
                    if workspace.message != "Hosted journal is synced." {
                        Text(workspace.message).font(.caption).foregroundStyle(theme.textSecondary).padding(Space.xs)
                    }
                    destination
                }
            }
            .sheet(isPresented: $showingSettings) {
                VStack(alignment: .leading, spacing: Space.md) {
                    HStack {
                        Text("Settings").font(AnchorTypography.pageTitle)
                        Spacer()
                        Button("Done") { showingSettings = false }.keyboardShortcut(.cancelAction)
                    }
                    HStack {
                        Text(workspace.message).foregroundStyle(theme.textSecondary)
                        Spacer()
                        Button("Sync journal") { Task { await workspace.syncNow() } }
                    }
                    Divider()
                    settingsActions
                }
                .buttonStyle(.plain)
                .padding(Space.lg).frame(width: 420).background(theme.canvas)
            }
            #else
        VStack(spacing: Space.sm) {
            HStack {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Anchor").font(AnchorTypography.pageTitle)
                    Text(workspace.message).font(.caption).foregroundStyle(theme.textSecondary)
                }
                Spacer()
                if workspace.showsSyncProgress { ProgressView().controlSize(.small) }
                Button {
                    Task { await workspace.syncNow() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.accessibilityLabel("Sync hosted journal")
                Menu {
                    settingsActions
                } label: {
                    Image(systemName: "ellipsis.circle").accessibilityLabel("Hosted journal settings")
                }
            }.padding(.horizontal, Space.md).padding(.top, Space.sm)
            journalTabs.padding(.horizontal, Space.md)
            destination
        }
            #endif
        }.environment(\.quarterGoals, QuarterGoals(records: quarterRecords))
            .environment(\.goalSuggestions, goalSuggestions)
            .environment(\.hostedGoalsWorkspace, workspace)
            .background(theme.canvas).sheet(isPresented: $showMetadata) { MetadataLibraryEditor().anchorTheme() }.sheet(
            isPresented: $showBehavior
        ) { BehaviorProfileEditor().anchorTheme() }.sheet(isPresented: $showPrivateHistory) {
            HostedPrivateHistory(workspace: workspace).anchorTheme()
        }.sheet(isPresented: $showReminders) {
            NavigationStack {
                ScrollView {
                    Card(padding: 0) { RemindersSettings(coordinator: remindersCoordinator) }
                        .disabled(remindersAccountSuspended)
                        .padding(Space.lg).frame(maxWidth: 680)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(theme.canvas)
                .navigationTitle("Apple Reminders")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showReminders = false }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, idealWidth: 560, minHeight: 440, idealHeight: 600)
            #endif
            .anchorTheme()
        }.sheet(isPresented: $showCalendars) {
            NavigationStack {
                ScrollView { CalendarSettings(coordinator: calendar, inSheet: true).padding(Space.lg) }
                    .navigationTitle("Calendars")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showCalendars = false } } }
            }
            #if os(macOS)
            .frame(minWidth: 480, idealWidth: 560, minHeight: 440, idealHeight: 600)
            #endif
            .anchorTheme()
        }.task(id: scenePhase) {
            guard scenePhase == .active else { return }
            calendar.resumeHostedPreview()
            while !Task.isCancelled {
                calendar.refreshHostedSelections()
                if calendar.hasCalendarSelection { _ = await calendar.sync(context: context, window: CalendarSyncPolicy.syncWindow(now: Date())) }
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }.task(id: tab) {
            if tab == .today, calendar.hasCalendarSelection, let interval = Calendar.current.dateInterval(of: .day, for: Date()) {
                _ = await calendar.sync(context: context, window: interval, publish: false)
            }
        }.task(id: reminderRefreshTrigger) {
            guard remindersEnabled, !remindersAccountSuspended, scenePhase == .active, workspace.status == .ready else { return }
            await remindersCoordinator.refreshOpenItems()
        }.onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            calendar.refreshHostedSelections()
        }.onChange(of: remindersEnabled) { _, enabled in
            if !enabled { remindersCoordinator.clearStatus() }
        }.onChange(of: scenePhase) { _, phase in
            if phase == .background { remindersCoordinator.clearStatus(); calendar.clearHostedPreview() }
        }.onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)) { _ in
            if scenePhase == .active { remindersRefreshRevision = UUID() }
        }.onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if scenePhase == .active { remindersRefreshRevision = UUID() }
        }.onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
            remindersAccountSuspended = true
            remindersCoordinator.clearStatus()
            calendar.clearHostedPreview()
        }.onChange(of: workspace.lastSync) { _, _ in
            // A currently verified owner has completed a fresh hosted pass.
            // This also handles an account notification that reopens in place.
            if remindersAccountSuspended, workspace.status == .ready {
                remindersAccountSuspended = false
                remindersRefreshRevision = UUID()
                if scenePhase == .active { calendar.resumeHostedPreview() }
            }
        }.onDisappear { remindersCoordinator.clearStatus(); calendar.clearHostedPreview() }
    }

    private struct ReminderRefreshTrigger: Equatable {
        let enabled: Bool
        let list: String
        let phase: ScenePhase
        let revision: UUID
    }

    private var reminderRefreshTrigger: ReminderRefreshTrigger {
        .init(enabled: remindersEnabled, list: remindersList, phase: scenePhase, revision: remindersRefreshRevision)

    }

    @ViewBuilder private var journalTabs: some View {
        #if os(iOS)
        if horizontalSizeClass == .compact {
            ViewThatFits(in: .horizontal) {
                compactTabs
                ScrollView(.horizontal, showsIndicators: false) { compactTabs }
            }
            .accessibilityIdentifier("anchor.hosted.tabs")
        } else {
            segmentedTabs
        }
        #else
        segmentedTabs
        #endif
    }

    private var segmentedTabs: some View {
        Picker("Journal", selection: $tab) {
            ForEach(AnchorTab.destinations, id: \.self) { Text($0.label) }
        }.pickerStyle(.segmented).accessibilityIdentifier("anchor.hosted.tabs")
    }

    private var compactTabs: some View {
        HStack(spacing: 2) {
            ForEach(AnchorTab.destinations, id: \.self) { item in
                Button { tab = item } label: {
                    Text(item.label).font(.caption.weight(.semibold)).fixedSize()
                        .padding(.horizontal, 4).frame(minWidth: 44, minHeight: 44)
                        .background(tab == item ? theme.surfaceRaised : .clear, in: Capsule())
                        .foregroundStyle(tab == item ? theme.textPrimary : theme.textSecondary)
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(tab == item ? .isSelected : [])
                    .accessibilityIdentifier("anchor.hosted.tab." + item.label.lowercased())
            }
        }.padding(.horizontal, 2).background(theme.surface, in: Capsule()).fixedSize(horizontal: true, vertical: false)
    }
}

private struct HostedPrivateHistory: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: AnchorHostedNativeWorkspace
    @State private var notes: [AnchorHostedPrivateRecoveryItem] = []
    @State private var loaded = false
    @State private var unavailable = false
    var body: some View {
        NavigationStack {
            Group {
                if unavailable {
                    ContentUnavailableView(
                        "Private notes unavailable", systemImage: "lock",
                        description: Text("Verify your Apple account or wait for sync."))
                } else if !loaded {
                    ProgressView()
                } else if notes.isEmpty {
                    ContentUnavailableView("No retained notes", systemImage: "note.text")
                } else {
                    List {
                        ForEach(notes) { note in
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Text(note.title).font(.headline)
                                if let date = note.modifiedAt {
                                    Text(date.formatted()).font(.caption).foregroundStyle(.secondary)
                                }
                                Text(note.text).textSelection(.enabled)
                                ShareLink(item: note.text) { Label("Share a copy", systemImage: "square.and.arrow.up") }
                                    .font(.caption)
                            }
                        }
                    }
                }
            }.navigationTitle("Private note history").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Refresh") { Task { await load() } } }
            }
        }.frame(minWidth: 320, minHeight: 400).task { await load() }
    }
    private func load() async {
        do {
            notes = try await workspace.privateRecoveryItems()
            unavailable = false
            loaded = true
        } catch {
            notes = []
            unavailable = true
            loaded = true
        }
    }
}

private struct HostedLogicalFocus: View {
    @Environment(\.anchorTheme) private var theme
    @Query(sort: \FocusSession.startedAt, order: .reverse) private var sessions: [FocusSession]
    @Query(sort: \Goal.title) private var goals: [Goal]
    @Query(sort: \Project.name) private var projects: [Project]
    @Query(sort: \SavedTag.name) private var tags: [SavedTag]
    let workspace: AnchorHostedNativeWorkspace
    @State private var showDetails = false
    @State private var intent = ""
    @State private var minutes = 25
    @State private var goalID: UUID?
    @State private var projectID: UUID?
    @State private var tagIDs: Set<UUID> = []
    @State private var showEnd = false
    @State private var endTarget: HostedTimerTarget?
    @State private var captureTarget: HostedTimerTarget?
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: Space.sm) {
                let timer = try? workspace.logicalTimerState()
                HStack {
                    Label("Focus", systemImage: "scope").font(AnchorTypography.sectionTitle)
                    Spacer()
                    if timer?.sessionID == nil {
                        Button(showDetails ? "Hide details" : "Details", systemImage: "slider.horizontal.3") {
                            showDetails.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(AnchorTypography.control)
                        .foregroundStyle(showDetails ? theme.textPrimary : theme.textSecondary)
                        .accessibilityValue(showDetails ? "Expanded" : "Collapsed")
                    }
                }
                if let timer, let id = timer.sessionID,
                    let session = sessions.first(where: { $0.id == id })
                {
                    Text(session.intent).font(.title2.weight(.semibold))
                    HStack {
                        TimelineView(.periodic(from: .now, by: 1)) { clock in
                            let seconds =
                                session.account.isOpenEnded
                                ? session.account.elapsed(at: clock.date)
                                : session.account.remaining(at: clock.date)
                            Text(duration(seconds)).font(.system(size: 30, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                        }
                        Text(session.state == .paused ? "Paused" : "Focusing").foregroundStyle(
                            theme.textSecondary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { controls(session, pending: timer.capturePending) }
                        VStack(alignment: .leading) { controls(session, pending: timer.capturePending) }
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack { activity.frame(minWidth: 240); startControls }
                        VStack(alignment: .leading) { activity; startControls }
                    }
                    if showDetails {
                        LabeledContent("Focus goal") {
                            Picker("Focus goal", selection: $goalID) {
                                Text("None").tag(UUID?.none)
                                ForEach(goals.filter { !$0.isArchived }) { Text($0.title).tag(Optional($0.id)) }
                            }.labelsHidden().accessibilityLabel("Focus goal")
                        }
                        LabeledContent("Project") {
                            Picker("Project", selection: $projectID) {
                                Text("None").tag(UUID?.none)
                                ForEach(projects.filter { !$0.isArchived }) { Text($0.name).tag(Optional($0.id)) }
                            }.labelsHidden().accessibilityLabel("Project")
                        }
                        HostedTagChoices(tags: tags, selected: $tagIDs)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.sheet(item: $captureTarget) { target in HostedDistractionEditor(workspace: workspace, target: target) }
            .confirmationDialog("End this focus session?", isPresented: $showEnd, titleVisibility: .visible) {
                Button("End", role: .destructive) { if let endTarget { submit("end_focus", target: endTarget) } }
            }
    }
    private var activity: some View {
        TextField("What are you working on?", text: $intent)
            .textFieldStyle(.plain)
            .padding(.horizontal, Space.sm)
            .frame(minHeight: 40)
            .background(theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.md))
            .onSubmit { if canStart { start() } }
    }

    private var canStart: Bool {
        !workspace.isBusy && !intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var startControls: some View {
        HStack(spacing: Space.xs) {
            HStack(spacing: 0) {
                adjustTime(by: -5)
                Menu {
                    ForEach([15, 25, 30, 45, 60, 90, 120, 0], id: \.self) { value in
                        Button(value == 0 ? "Open-ended" : "\(value) min") { minutes = value }
                    }
                } label: {
                    Text(minutes == 0 ? "Open" : "\(minutes) min")
                        .font(AnchorTypography.control.monospacedDigit())
                        .frame(minWidth: 58, minHeight: 40)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Focus duration")
                .accessibilityValue(minutes == 0 ? "Open-ended" : "\(minutes) minutes")
                adjustTime(by: 5)
            }
            .background(theme.surfaceRaised, in: Capsule())
            Button("Start") { start() }
                .buttonStyle(PrimaryButtonStyle(expands: false)).disabled(!canStart)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func adjustTime(by delta: Int) -> some View {
        Button {
            minutes += delta
        } label: {
            Image(systemName: delta < 0 ? "minus" : "plus")
                .font(.body.weight(.medium))
                .frame(width: 36, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!(0...1440).contains(minutes + delta))
        .accessibilityLabel(delta < 0 ? "Subtract 5 minutes" : "Add 5 minutes")
    }

    @ViewBuilder
    private func controls(_ session: FocusSession, pending: Bool) -> some View {
        Button("Log distraction") { captureTarget = target(for: session.id) }
        if pending {
            Text("Returning from a pause")
            Button("Nothing — just a break") { command("dismiss_capture", session: session) }
                .buttonStyle(.borderedProminent)
        } else {
            Button(session.state == .paused ? "Resume" : "Pause") {
                command(session.state == .paused ? "resume_focus" : "pause_focus", session: session)
            }.buttonStyle(.borderedProminent)
            if session.state == .running, !session.account.isOpenEnded {
                Button("Add 5 minutes") { command("extend_focus", session: session, minutes: 5) }
            }
            Button("End session", role: .destructive) {
                endTarget = target(for: session.id)
                showEnd = endTarget != nil
            }
        }
    }

    private func target(for sessionID: UUID) -> HostedTimerTarget? {
        guard let timerVersion = workspace.version(kind: "timerState", id: "active"),
            let sessionVersion = workspace.version(kind: "focusSession", id: sessionID.uuidString.lowercased())
        else { return nil }
        return .init(id: sessionID, sessionVersion: sessionVersion, timerVersion: timerVersion)
    }
    private func start() {
        guard let version = workspace.version(kind: "timerState", id: "active") else { return }
        var args: [String: Any] = [
            "requestId": UUID().uuidString.lowercased(), "confirm": true, "action": "start_focus",
            "expectedTimerVersion": version, "sessionID": UUID().uuidString.lowercased(), "intent": intent,
            "minutes": minutes, "tagIDStrings": tagIDs.map { $0.uuidString.lowercased() }.sorted(),
        ]
        if let goalID { args["goalID"] = goalID.uuidString.lowercased() }
        if let projectID { args["projectID"] = projectID.uuidString.lowercased() }
        Task {
            if await workspace.semantic(name: "anchor_hosted_timer_command", arguments: args, confirmed: true) {
                intent = ""
            }
        }
    }
    private func command(_ action: String, session: FocusSession, minutes: Int? = nil) {
        guard let target = target(for: session.id) else { return }
        submit(action, target: target, minutes: minutes)
    }
    private func submit(_ action: String, target: HostedTimerTarget, minutes: Int? = nil) {
        var args: [String: Any] = [
            "requestId": UUID().uuidString.lowercased(), "confirm": true, "action": action,
            "expectedTimerVersion": target.timerVersion, "sessionID": target.id.uuidString.lowercased(),
            "expectedSessionVersion": target.sessionVersion,
        ]
        if let minutes { args["minutes"] = minutes }
        Task { await workspace.semantic(name: "anchor_hosted_timer_command", arguments: args, confirmed: true) }
    }
    private func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct HostedTagChoices: View {
    let tags: [SavedTag]
    @Binding var selected: Set<UUID>
    var body: some View {
        if tags.contains(where: { !$0.isArchived }) {
            DisclosureGroup("Tags (\(selected.count))") {
                ForEach(tags.filter { !$0.isArchived }) { tag in
                    Toggle(
                        tag.name,
                        isOn: Binding(
                            get: { selected.contains(tag.id) },
                            set: { enabled in
                                if enabled && selected.count < 50 {
                                    selected.insert(tag.id)
                                } else if !enabled {
                                    selected.remove(tag.id)
                                }
                            }))
                }
            }
        }
    }
}

private struct HostedTimerTarget: Identifiable {
    let id: UUID
    let sessionVersion: String
    let timerVersion: String
}

private struct HostedDistractionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SavedTag.name) private var tags: [SavedTag]
    let workspace: AnchorHostedNativeWorkspace
    let target: HostedTimerTarget
    @State private var id = UUID()
    @State private var note = ""
    @State private var category: DistractionKind?
    @State private var tagIDs: Set<UUID> = []
    @State private var returnToFocus = true
    var body: some View {
        NavigationStack {
            Form {
                TextField("Private note", text: $note, axis: .vertical).lineLimit(3...8)
                Picker("Category", selection: $category) {
                    Text("Uncategorized").tag(DistractionKind?.none)
                    ForEach(DistractionKind.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                }
                HostedTagChoices(tags: tags, selected: $tagIDs)
                Toggle("Park and continue the session", isOn: $returnToFocus)
                Text(workspace.message).font(.caption).foregroundStyle(.secondary)
            }.navigationTitle("Capture a distraction").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(returnToFocus ? "Park" : "Capture and end") { save() }.disabled(workspace.blocksJournalInteraction)
                }
            }
        }.frame(minWidth: 320, minHeight: 400)
    }
    private func save() {
        var args: [String: Any] = [
            "action": "record_distraction", "requestId": UUID().uuidString.lowercased(), "confirm": true,
            "sessionID": target.id.uuidString.lowercased(), "expectedSessionVersion": target.sessionVersion,
            "expectedTimerVersion": target.timerVersion, "distractionID": id.uuidString.lowercased(),
            "didReturnToFocus": returnToFocus, "tagIDStrings": tagIDs.map { $0.uuidString.lowercased() }.sorted(),
        ]
        if let category { args["kind"] = category.rawValue }
        Task {
            if await workspace.semantic(
                name: "anchor_hosted_timer_command", arguments: args, confirmed: true, privateNote: note)
            {
                dismiss()
            }
        }
    }
}

private func hostedDayKey(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: date)
}
private func hostedISO(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private struct HostedCalendarPreview: View {
    @Environment(\.anchorTheme) private var theme
    let events: [GoogleCalendarEvent]
    var onEdit: ((GoogleCalendarEvent) -> Void)?
    var onRemove: ((GoogleCalendarEvent) -> Void)?
    @Query private var removals: [RemovedCalendarOccurrence]
    var body: some View {
        let removed = Set(removals.map(\.eventKey))
        let events = self.events.filter { !CalendarBlockVisibility.isHidden($0.linkKey, in: removed) }
        if !events.isEmpty {
            DisclosureGroup("Local calendar preview (\(events.count))") {
                ForEach(Array(events.enumerated()), id: \.offset) { _, event in
                    HStack {
                        Text(event.title)
                        Spacer()
                        Text(event.start.formatted(date: .omitted, time: .shortened))
                        if let onEdit { Button("Edit") { onEdit(event) } }
                        if let onRemove {
                            Button(role: .destructive) { onRemove(event) } label: {
                                Image(systemName: "trash")
                            }.accessibilityLabel("Remove from Anchor")
                        }
                    }
                        .font(.caption).foregroundStyle(theme.textSecondary)
                }
            }.font(.caption).padding(.vertical, Space.xs).accessibilityIdentifier("anchor.hosted.calendar.preview")
        }
    }
}

private struct HostedPlanner: View {
    @Environment(\.modelContext) private var calendarContext
    @Environment(\.anchorTheme) private var theme
    @Query(sort: \PlanBlock.plannedStart) private var blocks: [PlanBlock]
    @Query(sort: \ScheduleTemplate.createdAt) private var templates: [ScheduleTemplate]
    @Query private var completions: [HabitCompletion]
    let workspace: AnchorHostedNativeWorkspace
    @ObservedObject var calendar: CalendarSyncCoordinator
    @Binding var showRoutines: Bool
    let onCalendars: () -> Void
    let onOpenFocus: () -> Void
    @State private var day = Date()
    @State private var editing: PlanDraft?
    @State private var editingLog: HostedTimeLogDraft?
    @State private var editingTemplate: HostedTemplateDraft?
    @State private var placement: HostedHabitPlacement?
    @State private var confirmation: HostedDayConfirmationDraft?
    @State private var deleting: PlanBlock?
    @State private var deletingVersion: String?
    @State private var deletingOccurrenceDay: String?
    @State private var deletingExclusionVersion: String?
    @State private var archiveTemplate: ScheduleTemplate?
    @State private var archiveVersion: String?
    @State private var confirmDelete = false
    @State private var confirmCalendarDelete = false
    @State private var confirmHide = false
    @State private var pendingKeys = Set<String>()
    @Query private var removals: [RemovedCalendarOccurrence]

    private var visibleBlocks: [PlanBlock] {
        let keys = Set(removals.map(\.eventKey))
        return blocks.filter {
            !keys.contains(CalendarBlockVisibility.marker($0.id)) && !keys.contains($0.externalEventKey ?? "")
        }
    }

    private func removalKeys(_ block: PlanBlock) -> Set<String> {
        var keys: Set<String> = [CalendarBlockVisibility.marker(block.id)]
        if let key = block.externalEventKey { keys.insert(key) }
        let matches = calendar.selectedEvents(day: block.plannedStart).filter {
            $0.start == block.plannedStart && !$0.isAllDay && !$0.isCancelled &&
            CalendarBlockVisibility.normalized($0.title) == CalendarBlockVisibility.normalized(block.title)
        }
        if let exact = matches.first(where: { $0.linkKey == block.externalEventKey }) {
            for event in matches where event.end == exact.end && (event.linkKey == exact.linkKey ||
                (event.accountID == AppleCalendarStore.account) != (exact.accountID == AppleCalendarStore.account)) {
                keys.insert(event.linkKey)
            }
        } else if block.externalEventKey == nil {
            for event in matches where event.end == block.plannedEnd || matches.count == 1 {
                keys.insert(event.linkKey)
            }
        }
        return keys
    }

    private func rememberRemoval(_ keys: Set<String>) {
        do { try CalendarBlockVisibility.remember(keys, in: calendarContext.container) }
        catch { notice = "Couldn’t save calendar visibility. Try again." }
    }
    @State private var confirmArchive = false
    @State private var showCopy = false
    @State private var notice: String?
    private var dayKey: String { hostedDayKey(day) }
    private var dateZone: String { TimeZone.current.identifier }
    private var localHabits: [ScheduleTemplate] { templates.filter { $0.isActiveBehaviorHabit && $0.applies(to: day) } }
    private var usualTemplates: [ScheduleTemplate] { templates.filter { !$0.isArchived && !$0.isBehaviorHabit } }

    private var dayBlocks: [PlanBlock] {
        visibleBlocks.filter { Calendar.current.isDate(visibleStart($0), inSameDayAs: day) }.sorted {
            let first = visibleStart($0)
            let second = visibleStart($1)
            return first == second ? $0.id.uuidString < $1.id.uuidString : first < second
        }
    }
    private func visibleStart(_ block: PlanBlock) -> Date {
        block.isUnplannedTimeLog ? block.actualStartedAt ?? block.plannedStart : block.plannedStart
    }
    private func blockSummary(_ block: PlanBlock) -> String {
        let start = visibleStart(block)
        let time = start.formatted(date: .omitted, time: .shortened)
        if block.isUnplannedTimeLog {
            guard let end = block.actualEndedAt else { return time + " · Still happening" }
            return time + " · \(max(0, Int(end.timeIntervalSince(start))/60)) min"
        }
        return time + " · \(block.plannedSeconds/60) min"
    }

    var body: some View {
        Group {
            #if os(macOS)
            macSchedule
            #else
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                HStack {
                    Text("Schedule").font(AnchorTypography.pageTitle)
                    Spacer()
                    Button("Add block") { editing = PlanDraft(day: day) }
                    Menu {
                        Button("Log time") { editingLog = HostedTimeLogDraft(day: day) }
                        Button("Usual week item") { editingTemplate = HostedTemplateDraft(day: day, habit: false) }
                        Button("Habit") { editingTemplate = HostedTemplateDraft(day: day, habit: true) }
                        Button("Copy day") { showCopy = true }
                    } label: {
                        Image(systemName: "plus.circle").accessibilityLabel("More schedule actions")
                    }
                }
                DatePicker("Day", selection: $day, displayedComponents: .date)
                HostedCalendarPreview(events: calendar.preview(day: day), onEdit: { event in
                    if let block = CalendarBlockVisibility.previews([event], excluding: []).first {
                        editing = calendarDraft(block, preview: true)
                    }
                }, onRemove: { event in
                    pendingKeys = [event.linkKey]
                    confirmHide = true
                })
                if calendar.publisher?.isPublisher == true, calendar.hasCalendarSelection {
                    Button("Sync calendars for this day") {
                        if let interval = Calendar.current.dateInterval(of: .day, for: day) {
                            Task { _ = await calendar.sync(context: calendarContext, window: interval) }
                        }
                    }.font(.caption)
                }
                HStack {
                    Button("Refresh recurring plan") {
                        Task { await workspace.materializeDay(dayKey, timeZone: dateZone, confirmed: true) }
                    }
                    Spacer()
                    Button("Day check-in") { openDayConfirmation() }
                }
                if let notice { Text(notice).font(.caption).foregroundStyle(theme.textSecondary) }
                scheduleExtras
                if dayBlocks.isEmpty {
                    Text("No blocks scheduled for this day.").foregroundStyle(theme.textSecondary).frame(
                        maxWidth: .infinity, alignment: .leading)
                }
                ForEach(dayBlocks) { block in
                    Card {
                        HStack {
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Text(block.title).font(.headline)
                                Text(blockSummary(block)).foregroundStyle(theme.textSecondary)
                            }
                            Spacer()
                            if workspace.canEditCalendarBlock(block) {
                                Button("Edit") { editing = calendarDraft(block, preview: false) }
                            } else if editable(block) || manual(block) {
                                if block.isUnplannedTimeLog {
                                    Button("Edit") {
                                        editingLog = HostedTimeLogDraft(
                                            block: block,
                                            expectedVersion: workspace.version(
                                                kind: "planBlock", id: block.id.uuidString.lowercased()),
                                            expectedReviewVersion: workspace.version(
                                                kind: "actualEntry", id: block.id.uuidString.lowercased()))
                                    }
                                } else {
                                    Button("Edit") {
                                        editing = PlanDraft(
                                            block: block,
                                            expectedVersion: workspace.version(
                                                kind: "planBlock", id: block.id.uuidString.lowercased()))
                                    }
                                    if let timer = try? workspace.logicalTimerState(), timer.sessionID == nil {
                                        Button("Focus") { start(block) }
                                    }
                                }
                            } else {
                                Text(block.stateRaw).font(.caption).foregroundStyle(theme.textSecondary)
                                    .accessibilityIdentifier("anchor.hosted.plan.state." + block.id.uuidString.lowercased())
                            }
                            if workspace.canRemoveCalendarBlock(block) {
                                Button(role: .destructive) {
                                    deleting = block
                                    deletingVersion = workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased())
                                    confirmCalendarDelete = true
                                } label: { Image(systemName: "trash") }.accessibilityLabel("Remove imported calendar block")
                            } else if workspace.isCalendarProtected(blockID: block.id) || block.externalEventKey != nil {
                                Button(role: .destructive) {
                                    pendingKeys = removalKeys(block)
                                    confirmHide = true
                                } label: { Image(systemName: "trash") }.accessibilityLabel("Remove from Anchor")
                            } else if deletable(block) {
                                Button(role: .destructive) {
                                    deleting = block
                                    deletingVersion = workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased())
                                    let original = hostedDayKey(block.templateOccurrenceDay ?? block.plannedStart)
                                    deletingOccurrenceDay = original
                                    deletingExclusionVersion = block.templateID.flatMap {
                                        workspace.version(kind: "routineOccurrenceExclusion", id: $0.uuidString.lowercased() + "/" + original)
                                    }
                                    confirmDelete = true
                                } label: {
                                    Image(systemName: "trash")
                                }.accessibilityLabel("Delete block")
                            }
                        }
                    }
                }
            }.padding(Space.lg).frame(maxWidth: 780, alignment: .leading).frame(maxWidth: .infinity)
        }
            #endif
        }.sheet(item: $editing) { draft in HostedPlanEditor(workspace: workspace, calendar: calendar, draft: draft) }.sheet(
            item: $editingLog
        ) { draft in
            HostedTimeEditor(workspace: workspace, draft: draft, onDelete: {
                guard let block = blocks.first(where: { $0.id == draft.id }), manual(block), deletable(block) else { return }
                deleting = block
                deletingVersion = draft.expectedVersion
                deletingOccurrenceDay = hostedDayKey(block.plannedStart)
                deletingExclusionVersion = nil
                confirmDelete = true
            })
        }.sheet(item: $editingTemplate) { draft in
            HostedTemplateEditor(workspace: workspace, draft: draft)
        }.sheet(item: $placement) { draft in HostedHabitPlacementEditor(workspace: workspace, calendar: calendar, draft: draft) }.sheet(
            item: $confirmation
        ) { draft in HostedDayConfirmationEditor(workspace: workspace, draft: draft) }.sheet(isPresented: $showCopy) {
            HostedCopyDayEditor(workspace: workspace, source: day)
        }.confirmationDialog("Delete this entry?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let deleting, let deletingVersion, let deletingOccurrenceDay {
                    delete(deleting, version: deletingVersion, occurrenceDay: deletingOccurrenceDay, exclusionVersion: deletingExclusionVersion)
                }
            }
        }.confirmationDialog("Remove this imported calendar block from shared Anchor?", isPresented: $confirmCalendarDelete, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let deleting, let deletingVersion {
                    let keys = removalKeys(deleting)
                    Task {
                        if await workspace.removeCalendarBlock(deleting.id, expectedVersion: deletingVersion, confirmed: true) {
                            rememberRemoval(keys)
                        }
                    }
                }
            }
        }.confirmationDialog("Remove this occurrence from Anchor?", isPresented: $confirmHide, titleVisibility: .visible) {
            Button("Remove from Anchor", role: .destructive) { rememberRemoval(pendingKeys) }
        } message: {
            Text("Your calendar and recorded time stay unchanged.")
        }.task(id: dayKey) {
            if calendar.hasCalendarSelection, let interval = Calendar.current.dateInterval(of: .day, for: day) {
                _ = await calendar.sync(context: calendarContext, window: interval, publish: false)
            }
        }.confirmationDialog("Archive this recurring item?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive", role: .destructive) {
                if let archiveTemplate, let archiveVersion { archive(archiveTemplate, version: archiveVersion) }
            }
        }
    }
    @ViewBuilder private var scheduleExtras: some View {
        if !localHabits.isEmpty {
            Text("Habits").font(.headline)
            ForEach(localHabits) { habit in
                Card {
                    HStack {
                        let checked = completed(habit)
                        Button {
                            toggleHabit(habit, expected: checked)
                        } label: {
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        }.accessibilityLabel(checked ? "Uncheck \(habit.title)" : "Complete \(habit.title)")
                        Text(habit.title).font(.headline)
                        Spacer()
                        Button("Place") { openPlacement(habit) }.disabled(isPlaced(habit))
                        Menu {
                            Button("Edit") {
                                editingTemplate = HostedTemplateDraft(
                                    day: day, template: habit,
                                    expectedVersion: workspace.version(
                                        kind: "scheduleTemplate", id: habit.id.uuidString.lowercased()))
                            }
                            Button("Archive", role: .destructive) {
                                archiveTemplate = habit
                                archiveVersion = workspace.version(
                                    kind: "scheduleTemplate", id: habit.id.uuidString.lowercased())
                                confirmArchive = true
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        if !usualTemplates.isEmpty {
            DisclosureGroup("Usual week") {
                ForEach(usualTemplates) { template in
                    HStack {
                        Text(template.title)
                        Spacer()
                        Button("Edit") {
                            editingTemplate = HostedTemplateDraft(
                                day: day, template: template,
                                expectedVersion: workspace.version(
                                    kind: "scheduleTemplate", id: template.id.uuidString.lowercased()))
                        }
                        Button("Apply") { reconcile(template) }
                        Button("Archive", role: .destructive) {
                            archiveTemplate = template
                            archiveVersion = workspace.version(
                                kind: "scheduleTemplate", id: template.id.uuidString.lowercased())
                            confirmArchive = true
                        }
                    }.padding(.vertical, Space.xs)
                }
            }
        }
    }

    #if os(macOS)
    @Query private var sessions: [FocusSession]
    @State private var showDate = false
    @State private var recenter = 0
    @State private var previewBlocks: [PlanBlock] = []
    @State private var selectedActual: DayLedgerEntry?
    @State private var actualVersion: String?
    @State private var refreshing = false

    private var macSchedule: some View {
        let removed = Set(removals.map(\.eventKey))
        let events = calendar.preview(day: day).filter { !CalendarBlockVisibility.isHidden($0.linkKey, in: removed) }
        return VStack(spacing: Space.xs) {
            macToolbar
            if let notice {
                HStack {
                    Text(notice).font(.caption)
                    Button("Dismiss") { self.notice = nil }
                }
            }
            HStack(spacing: Space.xxs) {
                lane("Scheduled", "calendar") { editing = PlanDraft(day: day) }
                lane("Recorded", "clock") { editingLog = HostedTimeLogDraft(day: day) }
            }
            .padding(.leading, DayTimetable.timeRailWidth + 12)
            .padding(.horizontal, Space.lg)
            CalendarActuals(blocks: blocks, sessions: sessions, allBlocks: blocks) { data in
                ScrollViewReader { proxy in
                    ScrollView {
                        timetable(data).padding(.horizontal, Space.lg)
                    }
                    .task(id: dayKey + String(recenter)) {
                        await Task.yield()
                        let time = Calendar.current.isDateInToday(day) ? Date().addingTimeInterval(-7200)
                            : dayBlocks.first.map(visibleStart) ?? Calendar.current.startOfDay(for: day).addingTimeInterval(8 * 3600)
                        proxy.scrollTo(DayTimetable.hourAnchor(for: max(Calendar.current.startOfDay(for: day), time), on: day), anchor: .top)
                    }
                }
            }
        }
        .padding(.top, Space.sm)
        .onChange(of: events, initial: true) { _, items in
            previewBlocks = CalendarBlockVisibility.previews(items, excluding: removed)
        }
        .popover(isPresented: $showRoutines) {
            VStack {
                HStack {
                    Text("Habits and usual week").font(.headline)
                    Spacer()
                    Button("Done") { showRoutines = false }.keyboardShortcut(.cancelAction)
                }
                ScrollView { VStack(alignment: .leading, spacing: Space.sm) { scheduleExtras } }
            }.padding(Space.lg).frame(width: 500, height: 500)
        }
        .sheet(item: $selectedActual) { entry in
            HostedRecordedEditor(workspace: workspace, entry: entry, version: actualVersion)
        }
    }

    @discardableResult
    private func record(_ entry: DayLedgerEntry, immediately: Bool = false, original: DayLedgerEntry? = nil) -> Bool {
        let version = workspace.version(kind: "actualEntry", id: entry.id.uuidString.lowercased())
        if immediately {
            if let issue = HostedRecordedEditor.issue(entry, now: Date()) { notice = issue; return false }
            do {
                try workspace.saveRecordedTime(entry, original: original, version: version)
            } catch {
                notice = "Couldn’t save recorded time. Check the entry and retry."
                return false
            }
        } else {
            actualVersion = version
            selectedActual = entry
        }
        return true
    }

    private var macToolbar: some View {
        HStack(spacing: Space.sm) {
            Button { shiftDay(-1) } label: { Image(systemName: "chevron.left") }.help("Previous day")
            Button { showDate.toggle() } label: {
                HStack(spacing: Space.xxs) {
                    Text(day, format: .dateTime.weekday().day().month().year()).font(AnchorTypography.control)
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }.popover(isPresented: $showDate) {
                DatePicker("Day", selection: $day, displayedComponents: .date)
                    .datePickerStyle(.graphical).labelsHidden().frame(width: 320).padding()
                    .onChange(of: day) { _, _ in showDate = false }
            }
            Button { shiftDay(1) } label: { Image(systemName: "chevron.right") }.help("Next day")
            Button("Today") { day = Date(); recenter += 1 }.buttonStyle(QuietButtonStyle(expands: false))
            Spacer()
            Button { onCalendars() } label: { Image(systemName: "calendar") }.help("Calendars")
            Button {
                refreshing = true
                Task {
                    defer { refreshing = false }
                    let requestedDay = day
                    await workspace.syncNow()
                    if calendar.hasCalendarSelection, let interval = Calendar.current.dateInterval(of: .day, for: requestedDay) {
                        if let issue = await calendar.sync(context: calendarContext, window: interval) {
                            notice = issue
                        }
                    }
                }
            } label: {
                if refreshing { ProgressView().controlSize(.small) }
                else { Image(systemName: "arrow.clockwise") }
            }.disabled(refreshing).accessibilityLabel("Sync journal and calendars")
                .help("Sync journal and calendars")
            Menu {
                Button("Day check-in") { openDayConfirmation() }
                Button("Copy day") { showCopy = true }
                Button("Refresh recurring plan") {
                    Task { await workspace.materializeDay(dayKey, timeZone: dateZone, confirmed: true) }
                }
                Divider()
                Button("Habits and usual week") { showRoutines = true }
                Button("Add habit") { editingTemplate = HostedTemplateDraft(day: day, habit: true) }
                Button("Add usual week item") { editingTemplate = HostedTemplateDraft(day: day, habit: false) }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
        }.buttonStyle(.plain).padding(.horizontal, Space.lg).padding(.vertical, Space.xs)
    }

    private func shiftDay(_ amount: Int) {
        day = Calendar.current.date(byAdding: .day, value: amount, to: day) ?? day
    }

    private func lane(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                Image(systemName: "plus").font(.caption)
            }.padding(.horizontal, Space.xs).frame(maxWidth: .infinity, minHeight: 32)
                .background(theme.surfaceRaised, in: .rect(cornerRadius: Radius.sm))
        }.buttonStyle(.plain).font(AnchorTypography.label).foregroundStyle(theme.textSecondary)
    }

    private func timetable(_ data: CalendarActualData) -> some View {
        let period = TimetableLayout.displayRange(for: day)
        let candidates = visibleBlocks.filter { !$0.isUnplannedTimeLog && $0.plannedStart < period.end && $0.plannedEnd > period.start }
        let mirrors = Set(CalendarBlockVisibility.mirrors(candidates).values.map(\.id))
        let plans = candidates.filter { !mirrors.contains($0.id) }
        let calendarIDs = workspace.calendarBlockIDs
        let previews = CalendarBlockVisibility.additional(previewBlocks, alongside: plans, imported: calendarIDs)
            .filter { $0.plannedStart < period.end && $0.plannedEnd > period.start }
        let timer = try? workspace.logicalTimerState()
        let entries = (plans + previews).map { block in
            let preview = previews.contains { $0.id == block.id }
            var actions = DayTimetable.HostedActions(preview: preview)
            if preview || workspace.canEditCalendarBlock(block) {
                actions.edit = { editing = calendarDraft(block, preview: preview) }
            } else if editable(block) {
                actions.edit = { editPlan(block) }
                if let timer, timer.sessionID == nil { actions.focus = { start(block) } }
            }
            if preview || calendarIDs.contains(block.id) || block.externalEventKey != nil {
                actions.remove = {
                    if !preview && workspace.canRemoveCalendarBlock(block) {
                        removeBlock(block)
                    } else {
                        pendingKeys = removalKeys(block)
                        confirmHide = true
                    }
                }
            } else if deletable(block) {
                actions.remove = { removeBlock(block) }
            }
            return DayTimetable.Entry(block: block, projectName: nil, linkedSession: nil,
                hasDifferentActiveSession: timer?.sessionID != nil,
                isCurrent: block.plannedStart <= Date() && Date() < block.plannedEnd, hostedActions: actions)
        }
        let actuals = CalendarActualData(entries: data.entries, edit: { entry in
            if let block = blocks.first(where: { $0.id == entry.id && $0.isUnplannedTimeLog }), manual(block) {
                editLog(block)
            } else {
                record(entry)
            }
        }, record: { entry in
            record(entry, immediately: true)
        }, available: data.available, ongoing: data.ongoing, storedLogIDs: data.storedLogIDs).matching(plans)
        return DayTimetable(day: day, entries: entries, actuals: actuals, onDropEntry: { drag, column, time in
            if drag.source == .actual, column == .done, var entry = data.entries.first(where: { $0.id == drag.id }),
               !data.storedLogIDs.contains(entry.id) {
                if drag.resizing { entry.end = max(entry.start.addingTimeInterval(300), time) }
                else { entry.end = time.addingTimeInterval(entry.end.timeIntervalSince(entry.start)); entry.start = time }
                return record(entry, immediately: true, original: data.entries.first { $0.id == entry.id })
            }
            if drag.source == .plan, column == .scheduled, let preview = previews.first(where: { $0.id == drag.id }) {
                // A local-only preview requires an explicit Save before sharing it with the planner.
                var draft = calendarDraft(preview, preview: true)
                if drag.resizing { draft.minutes = PlannerGrid.minutes(Int(time.timeIntervalSince(draft.start) / 60)) }
                else { draft.start = PlannerGrid.floor(time) }
                editing = draft
                return true
            }
            guard let block = blocks.first(where: { $0.id == drag.id }) else {
                notice = "Open the preview to save it in Anchor first."
                return false
            }
            if drag.source == .plan && column == .scheduled {
                let start = drag.resizing ? block.plannedStart : time
                let seconds = drag.resizing ? max(300, Int(time.timeIntervalSince(start))) : PlannerGrid.minutes(block.plannedSeconds / 60) * 60
                if let conflict = calendar.conflict(start: start, minutes: seconds / 60, excluding: block.id,
                                                    plans: blocks, removals: removals) {
                    notice = "Overlaps \(conflict.title). Next free at \(conflict.free.formatted(date: .abbreviated, time: .shortened))."
                    return false
                }
                if workspace.canEditCalendarBlock(block) {
                    var draft = calendarDraft(block, preview: false)
                    draft.start = PlannerGrid.floor(start)
                    draft.minutes = PlannerGrid.minutes(seconds / 60)
                    Task {
                        if !(await draft.save(in: workspace)) { notice = "Couldn’t move this event. Check for changes and retry." }
                    }
                    return true
                }
                Task {
                    if !(await workspace.moveScheduledBlock(block, start: start, seconds: seconds)) {
                        notice = workspace.isCalendarProtected(blockID: block.id) || block.externalEventKey != nil
                            ? "Move this event in Calendar." : "Couldn’t move this block. Check its status and try again."
                    }
                }
            } else if drag.source == .actual && column == .done && manual(block) {
                editLog(block, drag: drag, time: time)
            } else if drag.source == .plan && column == .done {
                if let log = actuals.recordedEntry(for: block.id), log.id != block.id {
                    actuals.edit(log)
                    return true
                }
                let start = drag.keepsTime ? block.plannedStart : time
                var entry = data.entries.first(where: { $0.id == block.id }) ?? DayLedgerEntry(
                    id: block.id, title: block.title, start: block.plannedStart, end: block.plannedEnd, sourcePlanID: block.id)
                entry.end = start.addingTimeInterval(entry.end.timeIntervalSince(entry.start))
                entry.start = start
                return record(entry, immediately: true, original: data.entries.first { $0.id == entry.id })
            } else { return false }
            return true
        }, onAddAt: { interval, dragged, column in
            if column == .scheduled {
                var draft = PlanDraft(day: interval.start)
                if dragged { draft.minutes = PlannerGrid.minutes(Int(interval.duration / 60)) }
                editing = draft
            } else {
                var draft = HostedTimeLogDraft(day: day)
                draft.start = interval.start
                draft.end = dragged ? interval.end : interval.start.addingTimeInterval(900)
                editingLog = draft
            }
        })
    }

    private func editPlan(_ block: PlanBlock) {
        editing = PlanDraft(block: block, expectedVersion: workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased()))
    }

    private func editLog(_ block: PlanBlock, drag: CalendarDrag? = nil, time: Date? = nil) {
        let id = block.id.uuidString.lowercased()
        var draft = HostedTimeLogDraft(block: block, expectedVersion: workspace.version(kind: "planBlock", id: id),
                                       expectedReviewVersion: workspace.version(kind: "actualEntry", id: id))
        if let time {
            if drag?.resizing == true { draft.end = max(draft.start.addingTimeInterval(300), time) }
            else { draft.end = time.addingTimeInterval(draft.end.timeIntervalSince(draft.start)); draft.start = time }
            guard !draft.ongoing, draft.end <= Date() else {
                notice = "Only finished time logs can move within the past."
                return
            }
            do { try draft.save(in: workspace) }
            catch { notice = "Couldn’t move this log. Try again." }
            return
        }
        editingLog = draft
    }

    private func removeBlock(_ block: PlanBlock) {
        deleting = block
        deletingVersion = workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased())
        if workspace.canRemoveCalendarBlock(block) {
            confirmCalendarDelete = true
        } else {
            let original = hostedDayKey(block.templateOccurrenceDay ?? block.plannedStart)
            deletingOccurrenceDay = original
            deletingExclusionVersion = block.templateID.flatMap {
                workspace.version(kind: "routineOccurrenceExclusion", id: $0.uuidString.lowercased() + "/" + original)
            }
            confirmDelete = true
        }
    }
    #endif

    private func calendarDraft(_ block: PlanBlock, preview: Bool) -> PlanDraft {
        var draft = PlanDraft(block: block, expectedVersion: workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased()))
        if preview {
            draft.previewStart = block.plannedStart
            draft.previewKeys = removalKeys(block).subtracting([CalendarBlockVisibility.marker(block.id)])
        } else {
            draft.calendarOverride = true
            draft.sourceKeys = removalKeys(block).subtracting([CalendarBlockVisibility.marker(block.id)])
        }
        return draft
    }

    private func editable(_ block: PlanBlock) -> Bool {
        block.stateRaw == "planned" && block.sessionID == nil && block.templateID == nil && !block.isUnplannedTimeLog
            && !workspace.isIntegrationProtected(blockID: block.id)
    }
    private func manual(_ block: PlanBlock) -> Bool {
        block.isUnplannedTimeLog && block.sessionID == nil && block.templateID == nil
            && block.externalEventKey == nil && block.reminderExternalIdentifier == nil
            && (workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased()) == nil
                || !workspace.isIntegrationProtected(blockID: block.id))
    }
    private func deletable(_ block: PlanBlock) -> Bool {
        if manual(block) { return true }
        guard !block.isUnplannedTimeLog, block.state != .inProgress,
              !workspace.isIntegrationProtected(blockID: block.id) else { return false }
        guard let timer = try? workspace.logicalTimerState() else { return false }
        if let sessionID = block.sessionID, timer.sessionID == sessionID { return false }
        return true
    }
    private func completed(_ habit: ScheduleTemplate) -> Bool {
        completions.first { $0.habitID == habit.id && Calendar.current.isDate($0.day, inSameDayAs: day) }?.isCompleted
            ?? false
    }
    private func isPlaced(_ habit: ScheduleTemplate) -> Bool {
        blocks.contains {
            $0.templateID == habit.id
                && Calendar.current.isDate($0.templateOccurrenceDay ?? $0.plannedStart, inSameDayAs: day)
        }
    }
    private func toggleHabit(_ habit: ScheduleTemplate, expected: Bool) {
        let key = dayKey
        let zone = dateZone
        Task {
            do {
                let snapshot = try await workspace.readPlannerDay(day: key, timeZone: zone, habitID: habit.id)
                guard snapshot.completionChecked == expected else {
                    notice = "This habit changed. Review its current status."
                    await workspace.syncNow()
                    return
                }
                await workspace.semantic(
                    name: "anchor_hosted_execute",
                    arguments: [
                        "action": "set_habit_completed", "requestId": UUID().uuidString.lowercased(), "confirm": true,
                        "habitID": habit.id.uuidString.lowercased(), "day": key, "timeZone": zone, "checked": !expected,
                        "expectedVersion": snapshot.version,
                    ], confirmed: true)
            } catch { notice = "Couldn’t verify this habit’s current status." }
        }
    }
    private func openPlacement(_ habit: ScheduleTemplate) {
        let selected = day
        let key = dayKey
        let zone = dateZone
        Task {
            do {
                let snapshot = try await workspace.readPlannerDay(day: key, timeZone: zone, habitID: habit.id)
                guard snapshot.placedBlockID == nil else {
                    notice = "This habit is already placed."
                    await workspace.syncNow()
                    return
                }
                placement = HostedHabitPlacement(habit: habit, day: selected, version: snapshot.version)
            } catch { notice = "Couldn’t verify this habit’s current schedule." }
        }
    }
    private func openDayConfirmation() {
        let key = dayKey
        let zone = dateZone
        Task {
            do {
                let snapshot = try await workspace.readPlannerDay(day: key, timeZone: zone)
                confirmation = HostedDayConfirmationDraft(
                    day: key, timeZone: zone, version: snapshot.version,
                    decision: DayPlanConfirmationDecision(rawValue: snapshot.decision ?? "later") ?? .later)
            } catch { notice = "Couldn’t verify the current usual week." }
        }
    }
    private func start(_ block: PlanBlock) {
        guard let timer = workspace.version(kind: "timerState", id: "active"),
            let version = workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased())
        else { return }
        Task {
            if await workspace.semantic(
                name: "anchor_hosted_timer_command",
                arguments: [
                    "action": "start_focus", "requestId": UUID().uuidString.lowercased(), "confirm": true,
                    "sessionID": UUID().uuidString.lowercased(), "expectedTimerVersion": timer, "intent": block.title,
                    "minutes": max(1, block.plannedSeconds / 60), "planBlockID": block.id.uuidString.lowercased(),
                    "expectedPlanVersion": version,
                ], confirmed: true)
            {
                onOpenFocus()
            }
        }
    }
    private func delete(_ block: PlanBlock, version: String, occurrenceDay: String, exclusionVersion: String?) {
        var arguments: [String: Any] = [
            "action": block.isUnplannedTimeLog ? "delete_time_log" : "delete_schedule_occurrence",
            "requestId": UUID().uuidString.lowercased(), "confirm": true,
            "id": block.id.uuidString.lowercased(), "expectedVersion": version, "preservePrivate": true,
        ]
        if !block.isUnplannedTimeLog {
            arguments["day"] = occurrenceDay
            arguments["timeZone"] = dateZone
            arguments["expectedExclusionVersion"] = exclusionVersion as Any? ?? NSNull()
        }
        Task {
            if !(await workspace.semantic(name: "anchor_hosted_execute", arguments: arguments, confirmed: true)) {
                notice = "Couldn’t remove this entry. Refresh the schedule and try again."
            }
        }
    }
    private func reconcile(_ template: ScheduleTemplate) {
        templateAction(template, action: "reconcile_schedule_template")
    }
    private func archive(_ template: ScheduleTemplate, version: String) {
        templateAction(template, action: "archive_schedule_template", expectedVersion: version)
    }
    private func templateAction(_ template: ScheduleTemplate, action: String, expectedVersion: String? = nil) {
        guard
            let version = expectedVersion
                ?? workspace.version(kind: "scheduleTemplate", id: template.id.uuidString.lowercased())
        else { return }
        let args: [String: Any] = [
            "action": action, "requestId": UUID().uuidString.lowercased(), "confirm": true,
            "id": template.id.uuidString.lowercased(), "expectedVersion": version, "day": dayKey, "timeZone": dateZone,
            "preservePrivate": true,
        ]
        Task { await workspace.semantic(name: "anchor_hosted_execute", arguments: args, confirmed: true) }
    }
}

#if os(macOS)
struct HostedRecordedEditor: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: AnchorHostedNativeWorkspace
    let original: DayLedgerEntry
    @State private var entry: DayLedgerEntry
    let version: String?
    @State private var failure: String?

    init(workspace: AnchorHostedNativeWorkspace, entry: DayLedgerEntry, version: String?) {
        self.workspace = workspace
        original = entry
        _entry = State(initialValue: entry)
        self.version = version
    }

    static func issue(_ entry: DayLedgerEntry, now: Date) -> String? {
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return "Enter an activity." }
        if title.utf16.count > 240 { return "Shorten the activity to 240 characters." }
        if entry.end <= entry.start { return "Choose an end time after the start." }
        if entry.end > now { return "Recorded time must be in the past." }
        return nil
    }

    var body: some View {
        TimelineView(.everyMinute) { clock in
            let issue = Self.issue(entry, now: clock.date)
            VStack(alignment: .leading, spacing: Space.md) {
                Text("Recorded time").font(.headline)
                TextField("Activity", text: $entry.title)
                DatePicker("Start", selection: $entry.start.plannerTime)
                DatePicker("End", selection: $entry.end.plannerTime)
                if let message = issue ?? failure {
                    Label(message, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        do {
                            try workspace.saveRecordedTime(entry, original: original, version: version)
                            dismiss()
                        } catch {
                            failure = "Couldn’t save. Check for changes and retry."
                        }
                    }.keyboardShortcut(.defaultAction).disabled(issue != nil)
                }
            }.onChange(of: entry) { failure = nil }
                .padding(Space.lg).frame(width: 390)
        }
    }
}
#endif

struct PlanDraft: Identifiable {
    var calendarOverride = false
    var previewKeys: Set<String> = []
    var sourceKeys: Set<String> = []
    var previewStart: Date?
    let id: UUID
    let existing: Bool
    let expectedVersion: String?
    var title: String
    var start: Date
    var minutes: Int
    var kind: PlanBlockKind
    var flexibility: ScheduleFlexibility
    var projectID: UUID?
    init(day: Date) {
        id = UUID()
        existing = false
        expectedVersion = nil
        title = ""
        start = PlannerGrid.floor(day)
        minutes = 25
        kind = .focus
        flexibility = .flexible
        projectID = nil
    }
    init(block: PlanBlock, expectedVersion: String?) {
        id = block.id
        existing = true
        self.expectedVersion = expectedVersion
        title = block.title
        start = PlannerGrid.floor(block.plannedStart)
        minutes = PlannerGrid.minutes(block.plannedSeconds / 60)
        kind = block.kind
        flexibility = block.flexibility
        projectID = block.projectID
    }

    var arguments: [String: Any]? {
        guard previewKeys.isEmpty, !existing || expectedVersion != nil else { return nil }
        var args: [String: Any] = [
            "requestId": UUID().uuidString.lowercased(), "confirm": true, "action": "save_plan_block",
            "id": id.uuidString.lowercased(), "expectedVersion": expectedVersion as Any? ?? NSNull(),
            "title": title, "plannedStart": hostedISO(start), "plannedSeconds": minutes * 60,
            "kindRaw": kind.rawValue, "flexibilityRaw": flexibility.rawValue,
            "projectID": projectID?.uuidString.lowercased() as Any? ?? NSNull(),
        ]
        if calendarOverride { args["calendarOverride"] = true }
        return args
    }

    @MainActor func save(in workspace: AnchorHostedNativeWorkspace) async -> Bool {
        guard workspace.status == .ready, !workspace.blocksJournalInteraction else { return false }
        if !previewKeys.isEmpty {
            guard let container = workspace.container else { return false }
            do { try savePreview(in: container) } catch { return false }
            Task { await workspace.checkHostedInForeground() }
            return true
        }
        guard let arguments else { return false }
        let container = workspace.container
        let saved = await workspace.semantic(name: "anchor_hosted_execute", arguments: arguments, confirmed: true)
        if saved, calendarOverride, let container, workspace.container === container, !sourceKeys.isEmpty {
            // Preview aliases must not count as removal requests for the publisher.
            try? CalendarBlockVisibility.remember(Set(sourceKeys.map(CalendarBlockVisibility.editedKey)), in: container)
        }
        return saved
    }

    // A preview has no shared ID. Save its edited copy and hide the provider
    // occurrence atomically. The provider keys stay in private annotations.
    @MainActor func savePreview(in container: ModelContainer) throws {
        let context = container.mainContext
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !previewKeys.isEmpty, previewKeys.allSatisfy({ GoogleCalendarEvent.linkedCalendar($0) != nil }),
              !name.isEmpty, name.utf16.count <= 240, (5...1440).contains(minutes),
              !context.hasChanges, expectedVersion == nil,
              try context.fetch(FetchDescriptor<RemovedCalendarOccurrence>()).allSatisfy({ !previewKeys.contains($0.eventKey) }),
              try context.fetch(FetchDescriptor<PlanBlock>()).allSatisfy({ $0.id != id && !previewKeys.contains($0.externalEventKey ?? "") })
        else { throw CocoaError(.fileWriteFileExists) }
        let copy = PlanBlock(id: id, projectID: projectID, title: name, plannedStart: start,
                             plannedSeconds: minutes * 60, kind: kind, flexibility: flexibility)
        context.insert(copy)
        for key in previewKeys { context.insert(RemovedCalendarOccurrence(eventKey: key)) }
        do { try context.save() } catch { context.rollback(); throw error }
    }
}

private extension CalendarSyncCoordinator {
    func conflict(start: Date, minutes: Int, excluding id: UUID?, excludingKeys: Set<String> = [], plans: [PlanBlock],
                  removals: [RemovedCalendarOccurrence]) -> PlannerGrid.Conflict? {
        let removed = Set(removals.map(\.eventKey))
        let visible = plans.filter {
            !removed.contains(CalendarBlockVisibility.marker($0.id)) && !removed.contains($0.externalEventKey ?? "")
        }
        let days = Set([start, start.addingTimeInterval(TimeInterval(minutes * 60))].map { Calendar.current.startOfDay(for: $0) })
        let events = days.flatMap { preview(day: $0) }.filter { !excludingKeys.contains($0.linkKey) }
        let imported = hostedCalendarIDs
        let local = events.compactMap { event -> PlanBlock? in
            guard !event.isCancelled, !event.isAllDay, event.end > start, !CalendarBlockVisibility.isHidden(event.linkKey, in: removed) else { return nil }
            let preview = PlanBlock(title: event.title, plannedStart: event.start, plannedSeconds: Int(event.end.timeIntervalSince(event.start)))
            preview.externalEventKey = event.linkKey
            // Use the same interval the user sees, including shortened imports.
            if visible.contains(where: {
                CalendarBlockVisibility.represents($0, preview: preview, imported: $0.externalEventKey != nil || imported.contains($0.id))
            }) { return nil }
            return preview
        }
        return PlannerGrid.conflict(start: start, seconds: minutes * 60, excluding: id, in: visible + local)
    }
}

private struct HostedPlanEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Project.name) private var projects: [Project]
    let workspace: AnchorHostedNativeWorkspace
    @ObservedObject var calendar: CalendarSyncCoordinator
    @State var draft: PlanDraft
    @State private var saving = false
    @State private var failure: String?
    @Query private var plans: [PlanBlock]
    @Query private var removals: [RemovedCalendarOccurrence]

    private var conflict: PlannerGrid.Conflict? {
        if let original = plans.first(where: { $0.id == draft.id }),
           original.plannedStart == draft.start && original.plannedSeconds == draft.minutes * 60 { return nil }
        return calendar.conflict(start: draft.start, minutes: draft.minutes, excluding: draft.id, excludingKeys: draft.previewKeys.union(draft.sourceKeys), plans: plans, removals: removals)
    }
    var body: some View {
        NavigationStack {
            Form {
                if !draft.previewKeys.isEmpty {
                    Text("Saves to your shared Anchor schedule only.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if draft.calendarOverride {
                    Text("Only this occurrence changes in Anchor.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                TextField("Activity", text: $draft.title)
                if let failure { Text(failure).foregroundStyle(.secondary).font(.caption) }
                DatePicker("Starts", selection: $draft.start.plannerTime)
                if let conflict {
                    Text("Overlaps \(conflict.title)").foregroundStyle(.secondary)
                    Button("Use \(conflict.free.formatted(date: .abbreviated, time: .shortened))") { draft.start = conflict.free }
                }
                Stepper("\(draft.minutes) minutes", value: $draft.minutes, in: 5...1440, step: 5)
                Picker("Kind", selection: $draft.kind) {
                    ForEach(PlanBlockKind.allCases, id: \.self) { Text($0.label) }
                }
                Picker("Flexibility", selection: $draft.flexibility) {
                    ForEach(ScheduleFlexibility.allCases, id: \.self) { Text($0.label) }
                }
                Picker("Project", selection: $draft.projectID) {
                    Text("None").tag(UUID?.none)
                    ForEach(projects.filter { !$0.isArchived || $0.id == draft.projectID }) {
                        Text($0.name).tag(Optional($0.id))
                    }
                }
                if !workspace.blocksJournalInteraction && workspace.message != "Hosted journal is synced." { Text(workspace.message).font(.caption).foregroundStyle(.secondary) }
            }
            #if os(macOS)
            .padding(.horizontal, Space.lg)
            .padding(.vertical, Space.md)
            .frame(minWidth: 360, idealWidth: 480, maxWidth: 540)
            #endif
            .navigationTitle(draft.existing ? "Edit block" : "New block").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { save() }.disabled(
                        saving || conflict != nil || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || workspace.blocksJournalInteraction)
                }
            }
        }.disabled(saving).frame(minWidth: 320, minHeight: 360)
    }
    private func save() {
        guard conflict == nil, !saving else { return }
        if !draft.previewKeys.isEmpty, let original = draft.previewStart, !calendar.preview(day: original).contains(where: { draft.previewKeys.contains($0.linkKey) }) {
            failure = "This event changed. Reopen it from Schedule."
            return
        }
        saving = true
        Task {
            defer { saving = false }
            if await draft.save(in: workspace) { dismiss() }
            else { failure = "Couldn’t save. Check the latest schedule and retry." }
        }
    }
}

private struct HostedTimeLogDraft: Identifiable {
    let id: UUID
    let existing: Bool
    let originalUpdate: Date?
    let expectedVersion: String?
    var title: String
    var notes: String
    let originalNotes: String
    let expectedReviewVersion: String?
    var start: Date
    var end: Date
    var ongoing: Bool
    var kind: PlanBlockKind
    var projectID: UUID?
    init(day: Date) {
        id = UUID()
        existing = false
        originalUpdate = nil
        expectedVersion = nil
        title = ""
        notes = ""
        originalNotes = ""
        expectedReviewVersion = nil
        start = PlannerGrid.floor(Calendar.current.isDateInToday(day) ? Date().addingTimeInterval(-900) : day)
        end = start.addingTimeInterval(900)
        ongoing = false
        kind = .focus
        projectID = nil
    }
    init(block: PlanBlock, expectedVersion: String?, expectedReviewVersion: String?) {
        id = block.id
        existing = true
        originalUpdate = block.updatedAt
        self.expectedVersion = expectedVersion
        title = block.title
        notes = block.recordedNotes
        originalNotes = block.recordedNotes
        self.expectedReviewVersion = expectedReviewVersion
        start = block.actualStartedAt ?? block.plannedStart
        end = block.actualEndedAt ?? Date()
        ongoing = block.actualEndedAt == nil
        kind = block.kind
        projectID = block.projectID
    }
    @MainActor func save(in workspace: AnchorHostedNativeWorkspace) throws {
        try workspace.saveTimeLog(id: id, existing: existing, expectedVersion: expectedVersion,
            expectedReviewVersion: expectedReviewVersion, originalUpdate: originalUpdate, title: title,
            start: start, end: ongoing ? nil : end, kind: kind, projectID: projectID,
            notes: notes == originalNotes ? nil : notes)
    }
}

func timeLogIssue(start: Date, end: Date?, now: Date) -> String? {
    if let end, end <= start { return "Choose an end time after the start." }
    if start > now { return "Choose a start time in the past." }
    if let end, end > now.addingTimeInterval(60) { return "End time is in the future. Choose Still happening or an earlier time." }
    return nil
}

private struct HostedTimeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Project.name) private var projects: [Project]
    let workspace: AnchorHostedNativeWorkspace
    @State var draft: HostedTimeLogDraft
    @State private var saveError: String?
    let onDelete: () -> Void
    @State private var now = Date()
    private var timeIssue: String? {
        timeLogIssue(start: draft.start, end: draft.ongoing ? nil : draft.end, now: now)
    }

    private var cannotSave: Bool {
        workspace.blocksJournalInteraction || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || timeIssue != nil
    }

    @ViewBuilder private var feedback: some View {
        if let issue = timeIssue ?? saveError {
            Text(issue).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { now = $0 }
        }
    }

    @ViewBuilder private var details: some View {
        if draft.existing { ScheduleEntryDetails(title: draft.title) }
        Picker("Kind", selection: $draft.kind) {
            ForEach(PlanBlockKind.allCases, id: \.self) { Text($0.label) }
        }
        Picker("Project", selection: $draft.projectID) {
            Text("None").tag(UUID?.none)
            ForEach(projects.filter { !$0.isArchived || $0.id == draft.projectID }) {
                Text($0.name).tag(Optional($0.id))
            }
        }
        TextField("Private notes", text: $draft.notes, axis: .vertical).lineLimit(2...5)
    }

    #if os(macOS)
    @Environment(\.anchorTheme) private var theme
    @FocusState private var typingActivity: Bool
    @State private var showDetails = false

    private var day: Binding<Date> {
        Binding(get: { draft.start }, set: { date in
            let calendar = Calendar.current
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: draft.start),
                                               to: calendar.startOfDay(for: date)).day ?? 0
            draft.start = date
            draft.end = calendar.date(byAdding: .day, value: days, to: draft.end) ?? draft.end
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            HStack {
                Text("Log time").font(.title3.bold())
                Spacer()
                if !draft.ongoing && draft.end > draft.start {
                    Text(Format.duration(draft.end.timeIntervalSince(draft.start)))
                        .monospacedDigit().foregroundStyle(theme.textSecondary)
                }
            }
            HStack(spacing: Space.xs) {
                Image(systemName: ActivityCategory.suggestion(for: draft.title).calendarSymbol(for: draft.title))
                    .foregroundStyle(theme.textSecondary).accessibilityHidden(true)
                TextField("Activity", text: $draft.title).textFieldStyle(.plain).focused($typingActivity)
            }
            .padding(.horizontal, Space.sm).frame(height: 36)
            .background(theme.surfaceRaised, in: .rect(cornerRadius: Radius.sm))
            HStack(spacing: Space.xs) {
                DatePicker("Date", selection: day, displayedComponents: .date)
                Spacer()
                DatePicker("Started", selection: $draft.start.plannerTime, displayedComponents: .hourAndMinute)
                if !draft.ongoing {
                    Image(systemName: "arrow.right").foregroundStyle(theme.textSecondary).accessibilityHidden(true)
                    DatePicker("Ended", selection: $draft.end.plannerTime, displayedComponents: .hourAndMinute)
                }
            }.labelsHidden().datePickerStyle(.field).fixedSize(horizontal: false, vertical: true)
            HStack {
                Toggle("Still happening", isOn: $draft.ongoing)
                Spacer()
                Button { showDetails.toggle() } label: {
                    HStack(spacing: Space.xxs) {
                        Text("Details")
                        Image(systemName: showDetails ? "chevron.up" : "chevron.down").font(.caption)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(theme.textSecondary)
            }
            if showDetails || (!draft.ongoing && (!Calendar.current.isDate(draft.start, inSameDayAs: draft.end) || draft.end <= draft.start)) {
                Form {
                    if !draft.ongoing { DatePicker("End date", selection: $draft.end.plannerTime, displayedComponents: .date) }
                    if showDetails { details }
                }.formStyle(.columns)
            }
            feedback
            Divider()
            HStack(spacing: Space.sm) {
                if draft.existing && draft.expectedVersion != nil {
                    Button("Delete…", role: .destructive) {
                        dismiss()
                        DispatchQueue.main.async { onDelete() }
                    }.buttonStyle(.plain).foregroundStyle(theme.negative)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(cannotSave)
            }
        }
        .padding(Space.lg).frame(width: 444).fixedSize(horizontal: false, vertical: true)
        .background(theme.surface)
        .onAppear { typingActivity = true }
    }
    #else
    var body: some View {
        NavigationStack {
            Form {
                TextField("Activity", text: $draft.title)
                DatePicker("Started", selection: $draft.start.plannerTime)
                Toggle("Still happening", isOn: $draft.ongoing)
                if !draft.ongoing { DatePicker("Ended", selection: $draft.end.plannerTime) }
                details
                feedback
            }.navigationTitle("Log time").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(cannotSave) }
            }
        }.frame(minWidth: 320, minHeight: 400)
    }
    #endif

    private func save() {
        guard timeLogIssue(start: draft.start, end: draft.ongoing ? nil : draft.end, now: Date()) == nil else { return }
        guard draft.title.utf16.count <= 240 else { saveError = "Shorten the activity to 240 characters."; return }
        guard draft.notes.utf8.count <= 100_000 else { saveError = "Shorten the private notes."; return }
        do {
            try draft.save(in: workspace)
            dismiss()
        } catch {
            saveError = "Couldn’t save this log. Your draft is still here."
        }
    }
}

private struct HostedTemplateDraft: Identifiable {
    let id: UUID
    let existing: Bool
    let expectedVersion: String?
    let day: Date
    var title: String
    var projectID: UUID?
    var kind: PlanBlockKind
    var flexibility: ScheduleFlexibility
    var start: Date
    var minutes: Int
    var weekdayMask: Int
    var habit: Bool
    var suggested: Bool
    init(day: Date, habit: Bool) {
        id = UUID()
        existing = false
        expectedVersion = nil
        self.day = day
        title = ""
        projectID = nil
        kind = habit ? .routine : .focus
        flexibility = .flexible
        start = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        minutes = 25
        weekdayMask = 0
        self.habit = habit
        suggested = habit
    }
    init(day: Date, template: ScheduleTemplate, expectedVersion: String?) {
        id = template.id
        existing = true
        self.expectedVersion = expectedVersion
        self.day = day
        title = template.title
        projectID = template.projectID
        kind = template.kind
        flexibility = template.flexibility
        start =
            Calendar.current.date(
                byAdding: .minute, value: template.startMinutesFromMidnight, to: Calendar.current.startOfDay(for: day))
            ?? day
        start = PlannerGrid.floor(start)
        minutes = PlannerGrid.minutes(template.plannedSeconds / 60)
        weekdayMask = template.weekdayMask
        habit = template.isBehaviorHabit
        suggested = template.habitUsesSuggestedTime
    }
}
private struct HostedTemplateEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Project.name) private var projects: [Project]
    let workspace: AnchorHostedNativeWorkspace
    @State var draft: HostedTemplateDraft
    var body: some View {
        NavigationStack {
            Form {
                TextField(draft.habit ? "Habit" : "Routine", text: $draft.title)
                if draft.habit { Toggle("Suggested time", isOn: $draft.suggested) }
                if !draft.habit || draft.suggested {
                    DatePicker("Time", selection: $draft.start.plannerTime, displayedComponents: .hourAndMinute)
                }
                Stepper("\(draft.minutes) minutes", value: $draft.minutes, in: 5...1440, step: 5)
                Picker("Kind", selection: $draft.kind) {
                    ForEach(PlanBlockKind.allCases, id: \.self) { Text($0.label) }
                }
                Picker("Flexibility", selection: $draft.flexibility) {
                    ForEach(ScheduleFlexibility.allCases, id: \.self) { Text($0.label) }
                }
                Picker("Project", selection: $draft.projectID) {
                    Text("None").tag(UUID?.none)
                    ForEach(projects.filter { !$0.isArchived || $0.id == draft.projectID }) {
                        Text($0.name).tag(Optional($0.id))
                    }
                }
                Section("Days") {
                    ForEach(ScheduleWeekday.allCases, id: \.self) { weekday in
                        Toggle(
                            weekday.label,
                            isOn: Binding(
                                get: { draft.weekdayMask == 0 || draft.weekdayMask & weekday.bit != 0 },
                                set: { enabled in
                                    var mask = draft.weekdayMask == 0 ? 127 : draft.weekdayMask
                                    if enabled { mask |= weekday.bit } else { mask &= ~weekday.bit }
                                    if mask != 0 { draft.weekdayMask = mask == 127 ? 0 : mask }
                                }))
                    }
                }
                Text(workspace.message).font(.caption).foregroundStyle(.secondary)
            }.navigationTitle(draft.habit ? "Habit" : "Usual week item").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(
                        workspace.blocksJournalInteraction || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.frame(minWidth: 320, minHeight: 440)
    }
    private func save() {
        let id = draft.id.uuidString.lowercased()
        let version = draft.expectedVersion
        guard !draft.existing || version != nil else { return }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: draft.start)
        let minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        let args: [String: Any] = [
            "action": "save_schedule_template", "requestId": UUID().uuidString.lowercased(), "confirm": true, "id": id,
            "expectedVersion": version as Any? ?? NSNull(), "title": draft.title,
            "projectID": draft.projectID?.uuidString.lowercased() as Any? ?? NSNull(), "kindRaw": draft.kind.rawValue,
            "flexibilityRaw": draft.flexibility.rawValue, "startMinutesFromMidnight": minutes,
            "plannedSeconds": draft.minutes * 60, "weekdayMask": draft.weekdayMask, "isBehaviorHabit": draft.habit,
            "habitUsesSuggestedTime": draft.suggested, "day": hostedDayKey(draft.day),
            "timeZone": TimeZone.current.identifier, "preservePrivate": true,
        ]
        Task {
            if await workspace.semantic(name: "anchor_hosted_execute", arguments: args, confirmed: true) { dismiss() }
        }
    }
}

private struct HostedHabitPlacement: Identifiable {
    let id = UUID()
    let habitID: UUID
    let title: String
    let day: Date
    let version: String
    var start: Date
    var minutes: Int
    init(habit: ScheduleTemplate, day: Date, version: String) {
        habitID = habit.id
        title = habit.title
        self.day = day
        self.version = version
        start =
            Calendar.current.date(
                byAdding: .minute, value: habit.startMinutesFromMidnight, to: Calendar.current.startOfDay(for: day))
            ?? day
        start = PlannerGrid.floor(start)
        minutes = PlannerGrid.minutes(habit.plannedSeconds / 60)
    }
}
private struct HostedHabitPlacementEditor: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: AnchorHostedNativeWorkspace
    @ObservedObject var calendar: CalendarSyncCoordinator
    @State var draft: HostedHabitPlacement
    @Query private var plans: [PlanBlock]
    @Query private var removals: [RemovedCalendarOccurrence]

    private var conflict: PlannerGrid.Conflict? {
        calendar.conflict(start: draft.start, minutes: draft.minutes, excluding: nil, plans: plans, removals: removals)
    }
    var body: some View {
        NavigationStack {
            Form {
                Text(draft.title).font(.headline)
                DatePicker("Place at", selection: $draft.start.plannerTime, displayedComponents: .hourAndMinute)
                if let conflict {
                    Text("Overlaps \(conflict.title)").foregroundStyle(.secondary)
                    if Calendar.current.isDate(conflict.free, inSameDayAs: draft.day) {
                        Button("Use \(conflict.free.formatted(date: .abbreviated, time: .shortened))") { draft.start = conflict.free }
                    }
                }
                Stepper("\(draft.minutes) minutes", value: $draft.minutes, in: 5...1440, step: 5)
                Text(workspace.message).font(.caption).foregroundStyle(.secondary)
            }.navigationTitle("Place habit").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Place") {
                        Task {
                            let args: [String: Any] = [
                                "action": "place_habit", "requestId": UUID().uuidString.lowercased(), "confirm": true,
                                "habitID": draft.habitID.uuidString.lowercased(), "id": UUID().uuidString.lowercased(),
                                "day": hostedDayKey(draft.day), "timeZone": TimeZone.current.identifier,
                                "plannedStart": hostedISO(draft.start), "plannedSeconds": draft.minutes * 60,
                                "expectedVersion": draft.version,
                            ]
                            if await workspace.semantic(name: "anchor_hosted_execute", arguments: args, confirmed: true)
                            {
                                dismiss()
                            }
                        }
                    }.disabled(workspace.blocksJournalInteraction || conflict != nil)
                }
            }
        }.frame(minWidth: 320, minHeight: 260)
    }
}

private struct HostedDayConfirmationDraft: Identifiable {
    let id = UUID()
    let day: String
    let timeZone: String
    let version: String
    var decision: DayPlanConfirmationDecision
}
private struct HostedDayConfirmationEditor: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: AnchorHostedNativeWorkspace
    @State var draft: HostedDayConfirmationDraft
    var body: some View {
        NavigationStack {
            Form {
                Picker("Plan for \(draft.day)", selection: $draft.decision) {
                    Text("Usual week").tag(DayPlanConfirmationDecision.usual)
                    Text("Adjusted").tag(DayPlanConfirmationDecision.adjusted)
                    Text("Decide later").tag(DayPlanConfirmationDecision.later)
                }
                Text(workspace.message).font(.caption).foregroundStyle(.secondary)
            }.navigationTitle("Day check-in").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if await workspace.semantic(
                                name: "anchor_hosted_execute",
                                arguments: [
                                    "action": "record_day_confirmation", "requestId": UUID().uuidString.lowercased(),
                                    "confirm": true, "day": draft.day, "timeZone": draft.timeZone,
                                    "decision": draft.decision.rawValue, "expectedVersion": draft.version,
                                ], confirmed: true)
                            {
                                dismiss()
                            }
                        }
                    }.disabled(workspace.blocksJournalInteraction)
                }
            }
        }.frame(minWidth: 320, minHeight: 260)
    }
}
private struct HostedCopyDayEditor: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: AnchorHostedNativeWorkspace
    let source: Date
    @State private var target = Date()
    var body: some View {
        NavigationStack {
            Form {
                Text("Copy eligible planned entries from \(source.formatted(date:.abbreviated,time:.omitted)).")
                DatePicker("Copy to", selection: $target, displayedComponents: .date)
                Text(workspace.message).font(.caption).foregroundStyle(.secondary)
            }.navigationTitle("Copy day").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Copy") {
                        Task {
                            if await workspace.semantic(
                                name: "anchor_hosted_execute",
                                arguments: [
                                    "action": "copy_day", "requestId": UUID().uuidString.lowercased(), "confirm": true,
                                    "day": hostedDayKey(source), "targetDay": hostedDayKey(target),
                                    "timeZone": TimeZone.current.identifier,
                                ], confirmed: true)
                            {
                                dismiss()
                            }
                        }
                    }.disabled(workspace.blocksJournalInteraction || Calendar.current.isDate(source, inSameDayAs: target))
                }
            }
        }.frame(minWidth: 320, minHeight: 260).onAppear {
            target = Calendar.current.date(byAdding: .day, value: 1, to: source) ?? source
        }
    }
}

#endif

#if !os(watchOS)
public struct AnchorHostedMigrationConsentView: View {
    @Environment(\.dismiss) private var dismiss
    let sourceReady: Bool
    let prepare: (String) async throws -> Void
    @State private var quiesced = false
    @State private var ticket = ""
    @State private var preparing = false
    @State private var errorMessage: String?
    public init(sourceReady: Bool, prepare: @escaping (String) async throws -> Void) {
        self.sourceReady = sourceReady
        self.prepare = prepare
    }
    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Space.md) {
                Text("Hosted Anchor journal").font(AnchorTypography.pageTitle)
                Text(
                    "ChatGPT will be able to work with your planner and history even when your Mac and iPhone are off. This changes the journal’s shared authority. Your original private iCloud journal is preserved."
                )
                Text(
                    "Private notes, learned keywords, and device integration identifiers never enter the hosted journal. Private annotations use your encrypted iCloud storage."
                ).foregroundStyle(.secondary)
                SecureField("Hosted journal enrollment code from ChatGPT", text: $ticket)
                Toggle("I’ve finished syncing and closed Anchor on my other Macs, iPhones and Watch", isOn: $quiesced)
                if !sourceReady {
                    Text("Finish any active timer and wait for iCloud sync to complete before preparing the journal.")
                        .foregroundStyle(.secondary)
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                if preparing { ProgressView() }
                Button("Prepare hosted journal") {
                    preparing = true
                    Task {
                        do {
                            try await prepare(ticket.trimmingCharacters(in: .whitespacesAndNewlines))
                            ticket = ""
                            dismiss()
                        } catch {
                            errorMessage =
                                "Anchor couldn’t safely prepare the source journal. Your existing data is preserved."
                            preparing = false
                        }
                    }
                }.buttonStyle(.borderedProminent).disabled(
                    !sourceReady || !quiesced || preparing
                        || ticket.trimmingCharacters(in: .whitespacesAndNewlines).count != 64)
                Spacer(minLength: 0)
            }.padding(Space.lg).frame(maxWidth: 560).toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(preparing) }
            }
        }.interactiveDismissDisabled(preparing)
    }
}
#endif
