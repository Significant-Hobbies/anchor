#if !os(watchOS)
import SwiftUI

/// These actions stay in the pinned header when Schedule scrolls to the current hour.
struct ScheduleCalendarControls: View {
    @Environment(\.anchorTheme) private var theme
    @ObservedObject var coordinator: CalendarSyncCoordinator
    @Binding var showsEvents: Bool
    @Binding var showsCalendars: Bool
    let syncing: Bool
    let updated: Date?
    let issue: String?
    let refresh: () -> Void
    @State private var showsIssue = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.md) {
                feedback
                actions
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Space.xxs) {
                feedback
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.md) { actions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: Space.xxs) { actions }
                }
            }
        }
        .font(AnchorTypography.label)
        .buttonStyle(.plain)
        .foregroundStyle(theme.textPrimary)
        .alert("Calendar sync issue", isPresented: $showsIssue) {
            Button("Retry", action: refresh)
            Button("Manage calendars") { showsCalendars = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(issue ?? "")
        }
    }

    @ViewBuilder private var feedback: some View {
        if coordinator.hasCalendarSelection {
            if syncing {
                Text("Checking calendars…")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            } else if let issue {
                Button { showsIssue = true } label: {
                    Label("Sync issue", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(theme.caution)
                }
                .accessibilityHint(issue)
            } else if let updated {
                Text("Synced \(updated.formatted(date: .omitted, time: .shortened))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(theme.textSecondary)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        Button { showsEvents.toggle() } label: {
            Label(showsEvents ? "Hide events" : "Events", systemImage: "list.bullet")
                .foregroundStyle(showsEvents ? theme.positive : theme.textPrimary)
                .calendarHitArea()
        }
        .accessibilityIdentifier("anchor.schedule.events")

        Button { showsCalendars = true } label: {
            Label(coordinator.hasCalendarSelection ? "Calendars" : "Choose calendars", systemImage: "calendar")
                .calendarHitArea()
        }
        .accessibilityIdentifier("anchor.schedule.sources")

        if coordinator.hasCalendarSelection {
            Button(action: refresh) {
                HStack(spacing: Space.xxs) {
                    if syncing { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                    Text("Refresh")
                }
                .padding(.horizontal, Space.xs)
                .calendarHitArea()
                .background(theme.surfaceRaised, in: Capsule())
            }
            .disabled(syncing)
            .accessibilityHint("Fetch the latest events from selected calendars")
            .accessibilityIdentifier("anchor.schedule.refresh")
        }
    }
}

private extension View {
    func calendarHitArea() -> some View {
        #if os(iOS)
        frame(minHeight: 44).contentShape(Rectangle())
        #else
        frame(minHeight: 28).contentShape(Rectangle())
        #endif
    }
}
#endif
