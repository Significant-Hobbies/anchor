#if !os(watchOS)
import AnchorCore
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
    @State private var ticket = ""
    @State private var showAbort = false
    @State private var showRevoke = false
    @State private var showActivation = false
    public init(workspace: AnchorHostedNativeWorkspace, onDirectRestore: @escaping () -> Void) {
        self.workspace = workspace
        self.onDirectRestore = onDirectRestore
    }
    public var body: some View {
        Group {
            if let container = workspace.container, workspace.status == .ready {
                HostedJournalContent(workspace: workspace, onRevoke: { showRevoke = true })
                    .modelContainer(container).anchorAppearance()
                    .environment(\.anchorHostedReplicaMode, true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.lg) {
                        Text("Hosted Anchor journal").font(AnchorTypography.pageTitle)
                        Text(workspace.message).foregroundStyle(.secondary)
                        if workspace.isBusy { ProgressView() }
                        switch workspace.status {
                        case .needsEnrollment:
                            Text(
                                "Use an enrollment code from Anchor in ChatGPT. Your planner and history will sync through the hosted journal. Private notes continue through your private iCloud."
                            )
                            .font(.subheadline).foregroundStyle(.secondary)
                            SecureField("Enrollment code", text: $ticket).textContentType(.oneTimeCode)
                            Button("Connect this device") {
                                let code = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
                                ticket = ""
                                Task { await workspace.enroll(ticket: code, confirmed: true) }
                            }.buttonStyle(.borderedProminent).disabled(
                                ticket.trimmingCharacters(in: .whitespacesAndNewlines).count != 64)
                        case .staging:
                            if workspace.snapshotCount > 0 {
                                ProgressView(
                                    value: Double(workspace.stagedCount), total: Double(workspace.snapshotCount))
                                Text("\(workspace.stagedCount) of \(workspace.snapshotCount) records staged").font(
                                    .caption)
                            }
                            if workspace.canActivate {
                                Button("Activate hosted journal") { showActivation = true }.buttonStyle(
                                    .borderedProminent)
                            } else {
                                Button("Stage and verify journal") { Task { await workspace.stage() } }.buttonStyle(
                                    .borderedProminent)
                            }
                            Button("Cancel migration", role: .destructive) { showAbort = true }
                        case .suspended:
                            Button("Reconnect") { Task { await workspace.restore() } }.buttonStyle(.borderedProminent)
                            Button("Forget revoked device") {
                                Task { await workspace.clearRetiredDevice(confirmed: true) }
                            }
                            Button("Cancel unactivated migration", role: .destructive) { showAbort = true }
                        case .bootstrapping, .checking:
                            Button("Try again") { Task { await workspace.restore() } }.buttonStyle(.bordered)
                        case .directRestored:
                            Button("Return to private iCloud") { onDirectRestore() }.buttonStyle(.borderedProminent)
                        case .ready: EmptyView()
                        }
                    }.padding(Space.lg).frame(maxWidth: 520, alignment: .leading).frame(maxWidth: .infinity)
                }
                .disabled(workspace.isBusy)
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if workspace.status != .ready { await workspace.restore() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled, workspace.status == .ready { await workspace.syncNow() }
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { workspace.suspend() } }
        .confirmationDialog(
            "Activate the verified hosted journal?", isPresented: $showActivation, titleVisibility: .visible
        ) {
            Button("Activate") { Task { await workspace.activate(confirmed: true) } }
        } message: {
            Text(
                "This selects the hosted planner and history as your current authority. Your original private iCloud source is retained. Private annotations stay in private iCloud."
            )
        }
        .confirmationDialog("Cancel this unactivated migration?", isPresented: $showAbort, titleVisibility: .visible) {
            Button("Cancel migration", role: .destructive) { Task { await workspace.abortMigration(confirmed: true) } }
        } message: {
            Text("Anchor must verify that the hosted authority was cancelled before reopening the original journal.")
        }
        .confirmationDialog("Revoke this device's hosted access?", isPresented: $showRevoke, titleVisibility: .visible)
        {
            Button("Revoke this device", role: .destructive) { Task { await workspace.revokeDevice(confirmed: true) } }
        } message: {
            Text("Other enrolled devices keep their access.")
        }
    }
}

private struct HostedJournalContent: View {
    @Environment(\.anchorTheme) private var theme
    let workspace: AnchorHostedNativeWorkspace
    let onRevoke: () -> Void
    @State private var tab: Tab = .today
    @State private var checklistDrafts: [ChecklistEntryDraftKey: String] = [:]
    enum Tab: String, CaseIterable {
        case today = "Today"
        case focus = "Focus"
        case schedule = "Schedule"
        case checklist = "Checklist"
        case history = "Analysis"
    }
    var body: some View {
        VStack(spacing: Space.sm) {
            HStack {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Anchor").font(AnchorTypography.pageTitle)
                    Text(workspace.message).font(.caption).foregroundStyle(theme.textSecondary)
                }
                Spacer()
                if workspace.isBusy { ProgressView().controlSize(.small) }
                Button {
                    Task { await workspace.syncNow() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Sync hosted journal")
                Menu {
                    Button("Revoke this device", role: .destructive, action: onRevoke)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }.padding(.horizontal, Space.md).padding(.top, Space.sm)
            Picker("Journal", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(
                .segmented
            ).accessibilityIdentifier("anchor.hosted.tabs").padding(.horizontal, Space.md)
            Group {
                switch tab {
                case .today: TodayScreen(onOpenSchedule: { tab = .schedule }, onOpenChecklist: { tab = .checklist })
                case .focus: HostedLogicalFocus(workspace: workspace)
                case .schedule: HostedPlanner(workspace: workspace)
                case .checklist: DailyChecklistScreen(textDrafts: $checklistDrafts)
                case .history: AnalyticsScreen()
                }
            }.disabled(workspace.isBusy)
        }.background(theme.canvas)
    }
}

private struct HostedLogicalFocus: View {
    @Environment(\.anchorTheme) private var theme
    @Query(sort: \FocusSession.startedAt, order: .reverse) private var sessions: [FocusSession]
    let workspace: AnchorHostedNativeWorkspace
    @State private var intent = ""
    @State private var minutes = 25
    @State private var showEnd = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                Text("Focus").font(AnchorTypography.pageTitle)
                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        if let timer = try? workspace.logicalTimerState(), let id = timer.sessionID,
                            let session = sessions.first(where: { $0.id == id })
                        {
                            Text(session.intent).font(.title2.weight(.semibold))
                            TimelineView(.periodic(from: .now, by: 1)) { clock in
                                let seconds =
                                    session.account.isOpenEnded
                                    ? session.account.elapsed(at: clock.date)
                                    : session.account.remaining(at: clock.date)
                                Text(duration(seconds)).font(.system(size: 56, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                            }
                            Text(session.state == .paused ? "Paused" : "Logical timer running").foregroundStyle(
                                theme.textSecondary)
                            if timer.capturePending {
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
                                Button("End session", role: .destructive) { showEnd = true }
                                    .confirmationDialog(
                                        "End this focus session?", isPresented: $showEnd, titleVisibility: .visible
                                    ) { Button("End", role: .destructive) { command("end_focus", session: session) } }
                            }
                        } else {
                            TextField("What would you like to focus on?", text: $intent)
                            Stepper(minutes == 0 ? "Open-ended" : "\(minutes) minutes", value: $minutes, in: 0...1440)
                            Button("Start focusing") { start() }.buttonStyle(.borderedProminent).disabled(
                                intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }.padding(Space.lg).frame(maxWidth: 680, alignment: .leading).frame(maxWidth: .infinity)
        }
    }
    private func start() {
        guard let version = workspace.version(kind: "timerState", id: "active") else { return }
        let args: [String: Any] = [
            "requestId": UUID().uuidString.lowercased(), "confirm": true, "action": "start_focus",
            "expectedTimerVersion": version,
            "sessionID": UUID().uuidString.lowercased(), "intent": intent, "minutes": minutes,
        ]
        Task {
            if await workspace.semantic(name: "anchor_hosted_timer_command", arguments: args, confirmed: true) {
                intent = ""
            }
        }
    }
    private func command(_ action: String, session: FocusSession, minutes: Int? = nil) {
        guard let timer = workspace.version(kind: "timerState", id: "active"),
            let version = workspace.version(kind: "focusSession", id: session.id.uuidString.lowercased())
        else { return }
        var args: [String: Any] = [
            "requestId": UUID().uuidString.lowercased(), "confirm": true, "action": action,
            "expectedTimerVersion": timer,
            "sessionID": session.id.uuidString.lowercased(), "expectedSessionVersion": version,
        ]
        if let minutes { args["minutes"] = minutes }
        Task { await workspace.semantic(name: "anchor_hosted_timer_command", arguments: args, confirmed: true) }
    }
    private func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct HostedPlanner: View {
    @Environment(\.anchorTheme) private var theme
    @Query(sort: \PlanBlock.plannedStart) private var blocks: [PlanBlock]
    let workspace: AnchorHostedNativeWorkspace
    @State private var day = Date()
    @State private var editing: PlanDraft?
    @State private var deleting: PlanBlock?
    @State private var confirmDelete = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                HStack {
                    Text("Schedule").font(AnchorTypography.pageTitle)
                    Spacer()
                    Button("Add block") { editing = PlanDraft(day: day) }
                }
                DatePicker("Day", selection: $day, displayedComponents: .date)
                Button("Refresh recurring plan") {
                    let formatter = DateFormatter()
                    formatter.calendar = Calendar(identifier: .gregorian)
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.timeZone = .current
                    formatter.dateFormat = "yyyy-MM-dd"
                    Task {
                        await workspace.materializeDay(
                            formatter.string(from: day), timeZone: TimeZone.current.identifier, confirmed: true)
                    }
                }
                ForEach(blocks.filter { Calendar.current.isDate($0.plannedStart, inSameDayAs: day) }) { block in
                    Card {
                        HStack {
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Text(block.title).font(.headline)
                                Text(
                                    block.plannedStart.formatted(date: .omitted, time: .shortened)
                                        + " · \(block.plannedSeconds/60) min"
                                ).foregroundStyle(theme.textSecondary)
                            }
                            Spacer()
                            if editable(block) {
                                Button("Edit") { editing = PlanDraft(block: block) }
                                Button(role: .destructive) {
                                    deleting = block
                                    confirmDelete = true
                                } label: {
                                    Image(systemName: "trash")
                                }.accessibilityLabel("Delete block")
                            } else {
                                Text(block.stateRaw).font(.caption).foregroundStyle(theme.textSecondary)
                            }
                        }
                    }
                }
            }.padding(Space.lg).frame(maxWidth: 780, alignment: .leading).frame(maxWidth: .infinity)
        }.sheet(item: $editing) { draft in HostedPlanEditor(workspace: workspace, draft: draft) }
            .confirmationDialog("Delete this planned block?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let deleting { delete(deleting) } }
            }
    }
    private func editable(_ block: PlanBlock) -> Bool {
        block.stateRaw == "planned" && block.sessionID == nil && block.templateID == nil
            && block.reminderExternalIdentifier == nil && block.externalEventKey == nil && !block.isUnplannedTimeLog
            && !workspace.isIntegrationProtected(blockID: block.id)
    }
    private func delete(_ block: PlanBlock) {
        guard let version = workspace.version(kind: "planBlock", id: block.id.uuidString.lowercased()) else { return }
        let args: [String: Any] = [
            "action": "delete_plan_block", "requestId": UUID().uuidString.lowercased(), "confirm": true,
            "id": block.id.uuidString.lowercased(), "expectedVersion": version,
        ]
        Task { await workspace.semantic(name: "anchor_hosted_execute", arguments: args, confirmed: true) }
    }
}

private struct PlanDraft: Identifiable {
    let id: UUID
    let existing: Bool
    var title: String
    var start: Date
    var minutes: Int
    var kind: PlanBlockKind
    var flexibility: ScheduleFlexibility
    var projectID: UUID?
    init(day: Date) {
        id = UUID()
        existing = false
        title = ""
        start = day
        minutes = 25
        kind = .focus
        flexibility = .flexible
        projectID = nil
    }
    init(block: PlanBlock) {
        id = block.id
        existing = true
        title = block.title
        start = block.plannedStart
        minutes = max(1, block.plannedSeconds / 60)
        kind = block.kind
        flexibility = block.flexibility
        projectID = block.projectID
    }
}

private struct HostedPlanEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Project.name) private var projects: [Project]
    let workspace: AnchorHostedNativeWorkspace
    @State var draft: PlanDraft
    var body: some View {
        NavigationStack {
            Form {
                TextField("Activity", text: $draft.title)
                DatePicker("Starts", selection: $draft.start)
                Stepper("\(draft.minutes) minutes", value: $draft.minutes, in: 1...1440)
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
                if !workspace.isBusy { Text(workspace.message).font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle(draft.existing ? "Edit block" : "New block")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(
                        draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || workspace.isBusy)
                }
            }
        }.frame(minWidth: 320, minHeight: 360)
    }
    private func save() {
        let id = draft.id.uuidString.lowercased()
        let version = workspace.version(kind: "planBlock", id: id)
        guard !draft.existing || version != nil else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let args: [String: Any] = [
            "requestId": UUID().uuidString.lowercased(), "confirm": true, "action": "save_plan_block", "id": id,
            "expectedVersion": version as Any? ?? NSNull(), "title": draft.title,
            "plannedStart": formatter.string(from: draft.start),
            "plannedSeconds": draft.minutes * 60, "kindRaw": draft.kind.rawValue,
            "flexibilityRaw": draft.flexibility.rawValue,
            "projectID": draft.projectID?.uuidString.lowercased() as Any? ?? NSNull(),
        ]
        Task {
            if await workspace.semantic(name: "anchor_hosted_execute", arguments: args, confirmed: true) { dismiss() }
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
                )
                .foregroundStyle(.secondary)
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
            }.padding(Space.lg).frame(maxWidth: 560)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(preparing) }
                }
        }.interactiveDismissDisabled(preparing)
    }
}
#endif
