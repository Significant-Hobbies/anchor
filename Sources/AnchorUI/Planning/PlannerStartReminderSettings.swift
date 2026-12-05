#if !os(watchOS)
import AnchorCore
import SwiftData
import SwiftUI
import UserNotifications

struct PlannerStartReminderSettings: View {
    @AppStorage(PlannerStartReminder.leadKey) private var localLead = PlannerStartReminder.defaultLead
    @Environment(\.modelContext) private var context
    @Query(PlannerContinuityPreferences.descriptor) private var preferences: [AnchorContinuityRecord]
    @State private var saveError = false

    private var lead: Int {
        PlannerContinuityPreferences.value(.plannerReminderLeadMinutes, in: preferences).flatMap { Int(exactly: $0) } ?? localLead
    }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var authorization: UNAuthorizationStatus?
    @State private var alertsDisabled = false

    var compact = false

    var body: some View {
        Group {
            if compact { controls } else { Card(padding: Space.lg) { controls } }
        }
        .task(id: scenePhase) { if scenePhase == .active { await refresh() } }
        .onChange(of: lead) { Task { await refresh() } }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            if compact {
                HStack {
                    Text("Entry reminders")
                    Spacer(minLength: Space.sm)
                    leadPicker.labelsHidden()
                }
            } else {
                #if os(iOS)
                LabeledContent("Entry reminders") { leadPicker.labelsHidden() }
                #else
                leadPicker
                #endif
            }
            if saveError {
                Text("Couldn’t save reminders.").font(.caption).foregroundStyle(.secondary)
            }
            if lead >= 0 {
                if !compact {
                    Text(authorization == .authorized && !alertsDisabled
                     ? "Alerts are on for upcoming entries and selected calendars on this device."
                     : "For upcoming entries on this device, including selected calendars.")
                    .font(.caption).foregroundStyle(.secondary)
                }
                if authorization == .notDetermined {
                    Button("Allow notifications") {
                        Task {
                            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                            await refresh()
                        }
                    }
                } else if authorization == .denied || alertsDisabled {
                    Text("Turn on alerts for Anchor in notification settings.")
                        .font(.caption)
                    Button("Open notification settings") {
                        #if os(iOS)
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                        #else
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { openURL(url) }
                        #endif
                    }
                }
            }
        }
    }

    private var leadPicker: some View {
        Picker("Entry reminders", selection: Binding(get: { lead }, set: { saveLead($0) })) {
            Text("Off").tag(-1)
            Text("At start time").tag(0)
            ForEach([1, 5, 10, 15, 30], id: \.self) { minutes in
                Text("\(minutes) min before").tag(minutes)
            }
        }
        .accessibilityIdentifier("anchor.planner.reminder-lead")
    }

    private func saveLead(_ value: Int) {
        if context.container.configurations.first?.isStoredInMemoryOnly == true, !DemoData.isRequested {
            localLead = value
            return
        }
        do {
            try PlannerContinuityPreferences.set(Double(value), for: .plannerReminderLeadMinutes, in: context.container)
            saveError = false
        } catch {
            saveError = true
        }
    }

    private func refresh() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorization = settings.authorizationStatus
        alertsDisabled = settings.alertSetting == .disabled
    }
}
#endif
