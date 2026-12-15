#if os(macOS) || os(iOS)
import AnchorCore
import SwiftData
import SwiftUI

/// The calendar preference group. Accounts and calendar choices are
/// device-local; the status line always states plainly what the last sync did.
public struct CalendarSettings: View {
    @Environment(\.anchorTheme) private var theme
    @Environment(\.modelContext) private var context
    @Query(sort: \PlanBlock.plannedStart) private var planBlocks: [PlanBlock]
    @ObservedObject private var coordinator: CalendarSyncCoordinator

    private let visibleInterval: DateInterval?

    public init(coordinator: CalendarSyncCoordinator, inSheet _: Bool = false, visibleInterval: DateInterval? = nil) {
        self.visibleInterval = visibleInterval
        _coordinator = ObservedObject(wrappedValue: coordinator)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            appleSettings
            Divider()
            Label("Google Calendar", systemImage: "calendar.badge.plus").font(AnchorTypography.sectionTitle)
            if let issue = coordinator.connectionIssue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(theme.caution)
            }
            if !coordinator.isConfigured {
                Text("Use Apple Calendar above to import your Google events. Direct Google sign-in isn’t enabled in this build.")
                    .foregroundStyle(theme.textSecondary)
            } else if coordinator.accounts.isEmpty {
                Text("Connect Google Calendar to see timed events in the day or week you open.")
                    .foregroundStyle(theme.textSecondary)
                connectButton
                syncStatus
            } else {
                syncStatus
                ForEach(coordinator.accounts) { account in
                    Card { accountSection(account) }
                }
                connectButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var appleSettings: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack {
                Label("Apple Calendar", systemImage: "calendar").font(AnchorTypography.sectionTitle)
                Spacer()
                if coordinator.appleSelection != nil {
                    Button { refreshApple() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Refresh Apple Calendar")
                }
            }
            Text("Timed events appear in Today and Schedule. Anchor never changes your calendars.")
                .font(.subheadline).foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if coordinator.appleChoices.isEmpty {
                Button {
                    Task { await coordinator.connectApple(context: context) }
                } label: {
                    Label(coordinator.requestingAppleAccess ? "Connecting…" : "Choose calendars", systemImage: "plus")
                }
                .disabled(coordinator.requestingAppleAccess)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("anchor.calendar.apple.connect")
            } else {
                Card(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(coordinator.appleChoices) { choice in
                            if choice.id != coordinator.appleChoices.first?.id { Divider() }
                            Toggle(isOn: Binding(
                                get: { coordinator.appleSelection?.contains(choice.id) == true },
                                set: { selected in
                                    var ids = coordinator.appleSelection ?? []
                                    if selected { ids.insert(choice.id) } else { ids.remove(choice.id) }
                                    coordinator.selectAppleCalendars(ids)
                                    refreshApple()
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(choice.title).font(.body.weight(.medium))
                                    Text(choice.source).font(.caption).foregroundStyle(theme.textSecondary)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                            .toggleStyle(.switch)
                            .padding(.horizontal, Space.md).padding(.vertical, Space.sm)
                        }
                    }
                }
            }
            if let retained = coordinator.availableSelection {
                Button("Clear unavailable calendars") {
                    coordinator.selectAppleCalendars(retained)
                    refreshApple()
                }
                .buttonStyle(.borderless)
            }
            if let status = coordinator.appleStatus {
                Text(status).font(.caption).foregroundStyle(theme.textSecondary)
            }
        }
        .task { await coordinator.syncApple(context: context) }
    }

    private func refreshApple() {
        Task {
            await coordinator.syncApple(context: context)
            if let visibleInterval { await coordinator.syncApple(context: context, window: visibleInterval) }
        }
    }

    private var connectButton: some View {
        Button {
            Task { await coordinator.connect() }
        } label: {
            Label(coordinator.isConnecting ? "Connecting…" :
                    (coordinator.accounts.isEmpty ? "Connect account" : "Add another account"),
                  systemImage: "plus")
        }
        .buttonStyle(.borderless)
        .disabled(coordinator.isConnecting)
        .accessibilityIdentifier("anchor.calendar.connect")
    }

    @ViewBuilder private var syncStatus: some View {
        if let status = coordinator.status {
            if coordinator.reconnectAccounts.isEmpty {
                Text(status).font(.subheadline).foregroundStyle(theme.textSecondary)
            } else {
                DisclosureGroup("Sync details") { Text(status).font(.caption).textSelection(.enabled) }
                    .font(AnchorTypography.detail).foregroundStyle(theme.textSecondary)
            }
        } else if !coordinator.accounts.isEmpty, let lastSync = coordinator.lastSyncedAt {
            Text("Last synced \(lastSync.formatted(date: .omitted, time: .shortened))")
                .font(.subheadline).foregroundStyle(theme.textSecondary)
        }
    }

    private func accountSection(_ account: ConnectedGoogleAccount) -> some View {
        let calendars = coordinator.availableCalendars[account.id] ?? []
        let ordered = calendars.filter(\.isPrimary) + calendars.filter { !$0.isPrimary }
        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName.isEmpty ? account.email : account.displayName)
                        .font(.headline)
                    if !account.displayName.isEmpty, !account.email.isEmpty,
                       account.displayName.caseInsensitiveCompare(account.email) != .orderedSame {
                        Text(account.email).font(.caption).foregroundStyle(theme.textSecondary)
                    }
                }
                Spacer()
                Menu {
                    Button("Reconnect account", systemImage: "person.crop.circle.badge.checkmark") {
                        reconnect(account)
                    }
                    .disabled(coordinator.isConnecting)
                    Button("Refresh calendars", systemImage: "arrow.clockwise") {
                        Task { await coordinator.refreshCalendars(accountID: account.id) }
                    }
                    Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                        Task {
                            if let visibleInterval {
                                await coordinator.sync(context: context, window: visibleInterval)
                            } else {
                                await coordinator.sync(context: context, blocks: planBlocks)
                            }
                        }
                    }
                    Button("Disconnect", role: .destructive) {
                        Task {
                            await coordinator.disconnect(accountID: account.id, context: context, blocks: planBlocks)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3)
                        .frame(minWidth: 32, minHeight: 32)
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More actions for \(account.displayName)")
            }
            if coordinator.reconnectAccounts.contains(account.id) {
                Label("Sign in again to refresh this account. Existing entries are saved.", systemImage: "exclamationmark.triangle")
                    .font(AnchorTypography.detail).foregroundStyle(theme.caution)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Reconnect account") { reconnect(account) }
                    .buttonStyle(QuietButtonStyle(expands: false))
                    .disabled(coordinator.isConnecting)
            } else if let issue = coordinator.calendarListIssues[account.id] {
                Text(issue).font(.subheadline).foregroundStyle(theme.caution)
            }
            if calendars.isEmpty && !coordinator.reconnectAccounts.contains(account.id) {
                Text("Choose Refresh calendars from the account menu.")
                    .font(.subheadline).foregroundStyle(theme.textSecondary)
            } else if !calendars.isEmpty {
                Text("Show in Today").font(.subheadline.weight(.medium)).foregroundStyle(theme.textSecondary)
                VStack(spacing: 0) {
                    ForEach(ordered) { calendar in
                        if calendar.id != ordered.first?.id { Divider() }
                        Toggle(isOn: selectionBinding(accountID: account.id, calendarID: calendar.id)) {
                            HStack(spacing: Space.xs) {
                                let usesAddress = calendar.isPrimary && calendar.title.caseInsensitiveCompare(account.email) == .orderedSame
                                Text(usesAddress ? "Primary calendar" : calendar.title)
                                if calendar.isPrimary && !usesAddress {
                                    Text("Primary").font(.caption).foregroundStyle(theme.textSecondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 40)
                            .contentShape(Rectangle())
                        }
                        .toggleStyle(.switch)
                        .padding(.horizontal, Space.sm)
                        .accessibilityIdentifier("anchor.calendar.toggle.\(calendar.id)")
                    }
                }
                .padding(.horizontal, Space.xs)
                .background(theme.surface, in: .rect(cornerRadius: Radius.md))
                .overlay { RoundedRectangle(cornerRadius: Radius.md).strokeBorder(theme.hairline) }
            }
        }
        .task {
            if (coordinator.availableCalendars[account.id] ?? []).isEmpty {
                await coordinator.refreshCalendars(accountID: account.id)
            }
        }
    }

    private func reconnect(_ account: ConnectedGoogleAccount) {
        Task {
            guard await coordinator.connect(reconnecting: account) else { return }
            if let visibleInterval {
                await coordinator.sync(context: context, window: visibleInterval)
            } else {
                await coordinator.sync(context: context, blocks: planBlocks)
            }
        }
    }

    private func selectionBinding(accountID: String, calendarID: String) -> Binding<Bool> {
        Binding(
            get: { coordinator.isCalendarSelected(accountID: accountID, calendarID: calendarID) },
            set: { coordinator.setCalendarSelected(accountID: accountID, calendarID: calendarID, selected: $0) }
        )
    }
}
#endif
