#if os(macOS) || os(iOS)
import AnchorCore
import SwiftUI

/// The Reminders preference group. The toggle is device-local (UserDefaults),
/// the list picker only appears after permission is granted, and the status
/// line always states plainly what the last sync did.
public struct RemindersSettings: View {
    @Environment(\.anchorTheme) private var theme
    @ObservedObject private var coordinator: RemindersSyncCoordinator
    @AppStorage(RemindersSyncCoordinator.enabledKey) private var enabled = false
    @AppStorage(RemindersSyncCoordinator.listIDKey) private var listID = ""
    @AppStorage(RemindersSyncCoordinator.exportDetailsKey) private var exportDetails = false

    public init(coordinator: RemindersSyncCoordinator) {
        _coordinator = ObservedObject(wrappedValue: coordinator)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            PreferenceInfoRow(
                systemImage: "checklist",
                title: "Sync scheduled entries",
                detail: "Today and the next seven days. Mark an entry done in either app."
            ) {
                Toggle("Sync planned blocks to Reminders", isOn: enabledBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            if enabled {
                PreferenceDivider()

                if !coordinator.availableLists.isEmpty {
                    PreferenceInfoRow(
                        systemImage: "list.bullet",
                        title: "Reminders list",
                        detail: "Where entries appear"
                    ) {
                        Picker("", selection: $listID) {
                            Text("Default list").tag("")
                            ForEach(coordinator.availableLists) { list in
                                Text(list.title).tag(list.id)
                            }
                        }
                        .labelsHidden()
                        .accessibilityLabel("Reminders list")
                    }
                    PreferenceDivider()
                }

                PreferenceInfoRow(
                    systemImage: "note.text",
                    title: "Include entry details",
                    detail: "Distraction and session notes stay out of Reminders."
                ) {
                    Toggle("", isOn: $exportDetails)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel("Include block details in reminders")
                }
            }

            if let status = coordinator.status {
                PreferenceDivider()
                Text(status)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, Space.md)
                    .padding(.bottom, Space.sm)
            } else if enabled, let lastSync = coordinator.lastSyncedAt {
                PreferenceDivider()
                Text("Last synced \(lastSync.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(theme.textTertiary)
                    .padding(.horizontal, Space.md)
                    .padding(.bottom, Space.sm)
            }
        }
        .disabled(coordinator.isSyncing)
        .padding(.vertical, Space.sm)
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { enabled },
            set: { newValue in
                if newValue {
                    Task {
                        if await coordinator.enable() {
                            enabled = true
                        }
                    }
                } else {
                    enabled = false
                    coordinator.clearStatus()
                }
            }
        )
    }
}
#endif
