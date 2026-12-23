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

    public init(coordinator: RemindersSyncCoordinator) {
        _coordinator = ObservedObject(wrappedValue: coordinator)
        _enabled = AppStorage(wrappedValue: false, RemindersSyncCoordinator.enabledKey, store: coordinator.preferences)
        _listID = AppStorage(wrappedValue: "", RemindersSyncCoordinator.listIDKey, store: coordinator.preferences)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            PreferenceInfoRow(
                systemImage: "checklist",
                title: "Show in Today",
                detail: "Anchor reads open reminders and never changes anything in Apple Reminders."
            ) {
                Toggle("Show Apple Reminders in Today", isOn: enabledBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            if enabled {
                PreferenceDivider()

                if !coordinator.availableLists.isEmpty {
                    PreferenceInfoRow(
                        systemImage: "list.bullet",
                        title: "Reminders list",
                        detail: "Read from this list"
                    ) {
                        Picker("", selection: $listID) {
                            Text("Default list").tag("")
                            if !listID.isEmpty && !coordinator.availableLists.contains(where: { $0.id == listID }) {
                                Text("Unavailable list").tag(listID)
                            }
                            ForEach(coordinator.availableLists) { list in
                                Text(list.title).tag(list.id)
                            }
                        }
                        .labelsHidden()
                        .accessibilityLabel("Reminders list")
                    }
                }
                Text("Includes overdue and undated reminders, plus those due today or in the next seven days. Complete them in Apple Reminders.")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, Space.md)
            }

            if let status = coordinator.status {
                PreferenceDivider()
                Text(status)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, Space.md)
                    .padding(.bottom, Space.sm)
            }
        }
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
