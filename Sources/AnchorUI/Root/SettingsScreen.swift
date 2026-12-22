// Mac and iPhone screens. The watch is a genuinely different shape — no
// file exporter, no pasteboard, no keyboard shortcuts — so it gets its own
// views in Watch/ rather than a pile of size guards in these.
#if !os(watchOS)
import AnchorCore
import PersonalSyncKit
import SwiftData
import SwiftUI

/// Day-to-day preferences and sync status, with a separate page for each integration.
public struct SettingsScreen: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.anchorWorkspaceMaxWidth) private var workspaceMaxWidth
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    @Environment(AnchorICloudSyncStatus.self) private var iCloudStatus: AnchorICloudSyncStatus?
    @Environment(AnchorDeviceCommands.self) private var deviceCommands: AnchorDeviceCommands?
    @Environment(ICloudDeviceRenewalController.self) private var iCloudRenewal: ICloudDeviceRenewalController?
    @Environment(AnchorDeviceExecutionAccess.self) private var deviceExecution: AnchorDeviceExecutionAccess?
    @Environment(\.anchorHostedMigrationRequest) private var hostedMigrationRequest
    @Query(sort: \AnchorPreferences.updatedAt, order: .reverse)
    private var preferences: [AnchorPreferences]
    @State private var detail: Detail?
    @State private var appearanceSaveError: String?
    private let storeKind: AnchorStore.StoreKind
    private let onShowOnboarding: (() -> Void)?
    #if os(macOS) || os(iOS)
    @AppStorage(RemindersSyncCoordinator.enabledKey) private var remindersEnabled = false
    @ObservedObject private var remindersCoordinator: RemindersSyncCoordinator
    @ObservedObject private var calendarCoordinator: CalendarSyncCoordinator
    #endif

    public init(
        storeKind: AnchorStore.StoreKind = .persistent,
        onShowOnboarding: (() -> Void)? = nil,
        remindersCoordinator: RemindersSyncCoordinator = RemindersSyncCoordinator(),
        calendarCoordinator: CalendarSyncCoordinator = CalendarSyncCoordinator()
    ) {
        self.storeKind = storeKind
        self.onShowOnboarding = onShowOnboarding
        #if os(macOS) || os(iOS)
        self.remindersCoordinator = remindersCoordinator
        self.calendarCoordinator = calendarCoordinator
        #endif
    }

    private enum Detail: String, Identifiable {
        case calendar = "Calendars"
        case reminders = "Apple Reminders"
        case assistant = "ChatGPT access"
        case deviceExecution = "Device execution"
        case projects = "Projects & tags"
        case patterns = "Patterns & replacements"
        #if os(macOS)
        case privacy = "Privacy & diagnostics"
        #else
        case privacy = "Privacy"
        #endif

        var id: Self { self }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                #if os(macOS)
                Text("Settings").font(AnchorTypography.pageTitle)
                #endif
                syncStatus
                if workspaceMaxWidth >= 880 && !typeSize.isAccessibilitySize {
                    HStack(alignment: .top, spacing: Space.lg) {
                        VStack(spacing: Space.lg) {
                            preferencesGroup
                            plannerGroup
                        }
                        .frame(maxWidth: .infinity)
                        VStack(spacing: Space.lg) {
                            connectionsGroup
                            helpRows
                        }
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    preferencesGroup
                    connectionsGroup
                    plannerGroup
                    helpRows
                }
            }
            .padding(Space.lg)
            .frame(maxWidth: workspaceMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(theme.canvas)
        .sheet(item: $detail) { selected in
            switch selected {
            case .projects:
                MetadataLibraryEditor().anchorTheme()
            case .patterns:
                BehaviorProfileEditor().anchorTheme()
            default:
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.lg) {
                            switch selected {
                            case .calendar:
                                CalendarSettings(coordinator: calendarCoordinator, inSheet: true)
                            case .reminders:
                                Card(padding: 0) {
                                    RemindersSettings(coordinator: remindersCoordinator)
                                }
                            case .assistant:
                                if let iCloudRenewal {
                                    AnchorAssistantAccessSettings(renewal: iCloudRenewal)
                                }
                            case .deviceExecution:
                                if let deviceExecution {
                                    AnchorDeviceExecutionSettings(access: deviceExecution)
                                }
                            case .privacy:
                                privacyPreferences
                                #if os(macOS)
                                DiagnosticsSettings()
                                #endif
                            default:
                                EmptyView()
                            }
                        }.padding(Space.lg).frame(maxWidth: 680)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(theme.canvas)
                    .navigationTitle(selected.rawValue)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { detail = nil }
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 480, idealWidth: 560, minHeight: 440, idealHeight: 600)
                #endif
                .anchorTheme()
            }
        }
    }

    private var syncStatus: some View {
        PreferenceGroup {
            PreferenceInfoRow(
                systemImage: "icloud",
                title: "iCloud sync",
                detail: storageContinuitySummary
            )
            .accessibilityIdentifier("anchor.settings.icloud-status")
        }
        .task { await iCloudStatus?.refreshAccount() }
    }

    private var preferencesGroup: some View {
        PreferenceGroup("Preferences") {
            VStack(alignment: .leading, spacing: Space.sm) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("Appearance")
                        Spacer(minLength: Space.md)
                        appearancePicker.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text("Appearance")
                        appearancePicker
                    }
                }
                if let appearanceSaveError {
                    Text(appearanceSaveError).font(AnchorTypography.detail).foregroundStyle(theme.negative)
                }
            }
            .padding(Space.md)

            Divider().padding(.horizontal, Space.md)
            PlannerStartReminderSettings(compact: true).padding(Space.md)
        }
    }

    private var connectionsGroup: some View {
        PreferenceGroup("Connected apps") {
            PreferenceActionRow(systemImage: "calendar", title: Detail.calendar.rawValue, detail: calendarSummary) {
                detail = .calendar
            }
            .accessibilityIdentifier("anchor.settings.calendars")
            PreferenceDivider()
            PreferenceActionRow(
                systemImage: "checklist",
                title: Detail.reminders.rawValue,
                detail: remindersCoordinator.status ?? (remindersEnabled
                    ? "Sync on for today and the next seven days"
                    : "Sync scheduled entries and completions")
            ) {
                detail = .reminders
            }
            if let iCloudRenewal {
                PreferenceDivider()
                PreferenceActionRow(systemImage: "link", title: Detail.assistant.rawValue,
                                    detail: assistantAccessSummary(iCloudRenewal)) {
                    detail = .assistant
                }
                .accessibilityIdentifier("anchor.settings.chatgpt-access")
            }
            if let deviceExecution {
                PreferenceDivider()
                PreferenceActionRow(systemImage: "desktopcomputer", title: Detail.deviceExecution.rawValue,
                                    detail: deviceExecution.stateLabel) {
                    detail = .deviceExecution
                }
                .accessibilityIdentifier("anchor.settings.device-execution")
            }
            if let deviceCommands {
                PreferenceDivider()
                remoteCommandsSettings(deviceCommands)
            }
            if let hostedMigrationRequest, storeKind == .persistent {
                PreferenceDivider()
                PreferenceActionRow(systemImage:"externaldrive.connected.to.line.below",title:"Hosted journal",detail:"Planner and history access while your devices are offline") {hostedMigrationRequest()}
            }
        }
    }

    private func assistantAccessSummary(_ renewal: ICloudDeviceRenewalController) -> String {
        if renewal.isBusy { return "Checking authorization…" }
        if renewal.lastError == .accountMismatch { return "Apple Account needs attention" }
        switch renewal.status.state {
        case .notEnrolled: return "Connect this device"
        case .pendingEnrollment: return "Finish enrollment"
        case .enrolled: return "Authorization renewal enabled"
        case .revocationPending: return "Revocation pending"
        }
    }

    private func remoteCommandsSettings(_ commands: AnchorDeviceCommands) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            PreferenceInfoRow(systemImage: "arrow.left.arrow.right", title: "Remote commands",
                              detail: commands.status)
            VStack(alignment: .leading, spacing: Space.sm) {
                #if os(macOS)
                Text("Allow connected Anchor assistants to change your planner and focus timer on this Mac while Anchor is running. Uses your private iCloud.")
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textSecondary)
                #else
                Text("Allow connected Anchor assistants to change your planner and focus timer while Anchor is open. Uses your private iCloud.")
                    .font(AnchorTypography.detail)
                    .foregroundStyle(theme.textSecondary)
                #endif
                if commands.isEnabled {
                    Text("Device: " + String(commands.deviceID.uuidString.prefix(8)))
                        .font(AnchorTypography.detail)
                        .foregroundStyle(theme.textTertiary)
                    if let lastSyncedAt = commands.lastSyncedAt {
                        Text("Last connected " + lastSyncedAt.formatted(date: .omitted, time: .shortened))
                            .font(AnchorTypography.detail)
                            .foregroundStyle(theme.textTertiary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { remoteCommandActions(commands) }
                        VStack(alignment: .leading) { remoteCommandActions(commands) }
                    }
                } else {
                    Button("Enable remote commands") { Task { await commands.enable() } }
                        .disabled(!commands.canEnable)
                        .accessibilityIdentifier("anchor.settings.remote-commands.enable")
                }
            }
            .padding(.horizontal, Space.md)
            .padding(.bottom, Space.md)
            #if os(iOS)
            .buttonStyle(.bordered)
            .controlSize(.large)
            #endif
        }
        .accessibilityIdentifier("anchor.settings.remote-commands")
    }

    @ViewBuilder
    private func remoteCommandActions(_ commands: AnchorDeviceCommands) -> some View {
        Button("Sync now") { Task { await commands.syncNow() } }
            .disabled(commands.isSyncing)
            .accessibilityIdentifier("anchor.settings.remote-commands.sync")
        Button("Turn off", role: .destructive) { Task { await commands.disable() } }
            .accessibilityIdentifier("anchor.settings.remote-commands.disable")
    }

    private var plannerGroup: some View {
        PreferenceGroup("Planner") {
            PreferenceActionRow(systemImage: "tag", title: Detail.projects.rawValue, detail: "Organize entries and set their colors") {
                detail = .projects
            }
            .accessibilityIdentifier("anchor.settings.manage-metadata")
            PreferenceDivider()
            PreferenceActionRow(systemImage: "arrow.trianglehead.branch", title: Detail.patterns.rawValue, detail: "Review recurring activities and what replaces them") {
                detail = .patterns
            }
            .accessibilityIdentifier("anchor.settings.patterns")
        }
    }

    private var helpRows: some View {
        PreferenceGroup("About Anchor") {
            PreferenceActionRow(systemImage: "hand.raised", title: Detail.privacy.rawValue,
                                detail: "Review privacy and device information") { detail = .privacy }
                .accessibilityIdentifier("anchor.settings.diagnostics")
            if let onShowOnboarding {
                PreferenceDivider()
                PreferenceActionRow(systemImage: "play.circle", title: "Replay onboarding",
                                    detail: "Take another tour of Anchor", action: onShowOnboarding)
            }
        }
    }

    private var appearancePicker: some View {
        Picker("Appearance", selection: appearanceBinding) {
            ForEach(AnchorAppearance.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Appearance")
        .accessibilityHint(appearanceScopeLabel)
        .accessibilityIdentifier("anchor.settings.appearance")
    }

    private var calendarSummary: String {
        var summaries: [String] = []
        let count = calendarCoordinator.appleSelection?.count ?? 0
        if count > 0 { summaries.append("Apple Calendar · \(count) selected") }
        if calendarCoordinator.isConnecting {
            summaries.append("Connecting to Google…")
        } else if calendarCoordinator.connectionIssue != nil || !calendarCoordinator.reconnectAccounts.isEmpty
                    || !calendarCoordinator.calendarListIssues.isEmpty {
            summaries.append("Google needs attention")
        } else if !calendarCoordinator.accounts.isEmpty {
            let accounts = calendarCoordinator.accounts.count
            summaries.append("Google · \(accounts) account\(accounts == 1 ? "" : "s")")
        }
        if !summaries.isEmpty { return summaries.joined(separator: "  •  ") }
        return calendarCoordinator.isConfigured ? "Apple Calendar and Google Calendar" : "Import events from Apple Calendar"
    }

    private var privacyPreferences: some View {
        let availability = TaggingService.availability
        return PreferenceGroup("On-device privacy") {
            PreferenceInfoRow(
                systemImage: availability.isAvailable ? "sparkles" : "checkmark.shield",
                title: "On-device intelligence",
                detail: availability.explanation,
                tint: availability.isAvailable ? theme.textPrimary : theme.caution
            )
            PreferenceDivider()
            PreferenceInfoRow(
                systemImage: "hand.raised",
                title: "Private notes in iCloud",
                detail: "Checklist and distraction notes sync through your private iCloud."
            )
            #if os(macOS)
            PreferenceDivider()
            PreferenceInfoRow(
                systemImage: "desktopcomputer",
                title: "Computer activity",
                detail: "Only aggregate active, tracked, and away seconds—never apps, windows, websites, keys, or pointer locations."
            )
            #endif
        }
    }

    private var storageContinuitySummary: String {
        switch storeKind {
        case .persistent:
            iCloudStatus?.message ?? "Checking iCloud…"
        case .localOnly:
            "Sync is off. Changes are saved on this device."
        case .inMemory:
            "Temporary data for this session."
        }
    }

    private var selectedAppearance: AnchorAppearance {
        AnchorPreferencesPolicy.appearance(in: preferences)
    }

    private var appearanceBinding: Binding<AnchorAppearance> {
        Binding(
            get: { selectedAppearance },
            set: { updateAppearance($0) }
        )
    }

    private var appearanceScopeLabel: String {
        switch storeKind {
        case .persistent: "One choice across your Anchor devices"
        case .localOnly: "Choose how Anchor looks on this device"
        case .inMemory: "Preview Anchor’s appearance for this session"
        }
    }

    private func updateAppearance(_ appearance: AnchorAppearance) {
        let preference: AnchorPreferences
        if let latest = AnchorPreferencesPolicy.latest(in: preferences) {
            preference = latest
        } else {
            preference = AnchorPreferences()
            context.insert(preference)
        }
        preference.appearance = appearance
        preference.updatedAt = Date()
        do {
            try context.save()
            appearanceSaveError = nil
        } catch {
            appearanceSaveError = "Anchor could not save the appearance choice. Try again."
        }
    }

}

#endif
